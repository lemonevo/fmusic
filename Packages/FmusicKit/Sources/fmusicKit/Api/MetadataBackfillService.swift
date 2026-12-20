//
//  MetadataBackfillService.swift
//  fmusicKit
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

import CryptoKit
import Foundation
import os.log

// MARK: - LibraryMetadataOverride

struct LibraryMetadataOverride: Codable, Sendable {
  var album: String?
  var title: String?
  var artist: String?
  var source: String
  var confidence: Int
  var updatedAt: Date
  var artworkURL: String?
  var artworkMissedAt: Date?
  var artworkAttempt: Int?
}

// MARK: - MetadataOverrideStore

/// Persists online album matches outside the library index, so a later full
/// WebDAV scan does not reset those songs to "Unknown Album".
final class MetadataOverrideStore: @unchecked Sendable {
  private static let legacy = MetadataOverrideStore()
  private static let registryLock = NSLock()
  nonisolated(unsafe) private static var stores = [AccountInfo: MetadataOverrideStore]()

  static func scoped(_ account: AccountInfo) -> MetadataOverrideStore {
    registryLock.withLock {
      if let cached = stores[account] { return cached }
      let digest = SHA256.hash(data: Data(account.ident.utf8)).map { String(format: "%02x", $0) }.joined()
      let value = MetadataOverrideStore(filename: "metadata-\(digest).json")
      stores[account] = value
      return value
    }
  }

  // Old records lacked an account. Only reuse one already reflected in that library.
  func confirmedOverride(for id: String, existing: Song?) -> LibraryMetadataOverride? {
    if let value = override(for: id) { return value }
    guard let existing, let album = existing.album?.name,
          let old = Self.legacy.override(for: id), old.album == album,
          old.artist == nil || old.artist == existing.artistDisplay else { return nil }
    return old
  }

  private static let missRetryInterval: TimeInterval = 7 * 24 * 60 * 60
  /// Bump to retry covers and album misses after the lookup strategy improves.
  private static let artworkAttemptVersion = 12
  private let lock = NSLock()
  private let fileURL: URL?
  private let log = OSLog(subsystem: "fmusic", category: "MetadataOverrides")
  private var entries = [String: LibraryMetadataOverride]()
  private var didLoad = false

  private init(filename: String = "metadata-overrides.json") {
    let support = FileManager.default.urls(
      for: .applicationSupportDirectory,
      in: .userDomainMask
    ).first
    self.fileURL = support?
      .appendingPathComponent("fmusic", isDirectory: true)
      .appendingPathComponent(filename)
  }

  func override(for songID: String) -> LibraryMetadataOverride? {
    lock.lock()
    defer { lock.unlock() }
    loadIfNeeded()
    guard let value = entries[songID],
          value.album?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    else { return nil }
    return value
  }

  func hasFreshMiss(for songID: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    loadIfNeeded()
    guard let value = entries[songID], value.album == nil else { return false }
    if (value.artworkAttempt ?? 0) < Self.artworkAttemptVersion { return false }
    return Date().timeIntervalSince(value.updatedAt) < Self.missRetryInterval
  }

  func shouldAttemptArtwork(for songID: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    loadIfNeeded()
    guard let value = entries[songID], value.album != nil else { return false }
    if (value.artworkAttempt ?? 0) < Self.artworkAttemptVersion { return true }
    if value.artworkURL != nil { return true }
    if let missed = value.artworkMissedAt,
       Date().timeIntervalSince(missed) < Self.missRetryInterval {
      return false
    }
    return true
  }

  func shouldAttemptAlbumArtwork(for albumID: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    loadIfNeeded()
    let key = "album:\(albumID)"
    guard let value = entries[key] else { return true }
    if (value.artworkAttempt ?? 0) < Self.artworkAttemptVersion { return true }
    if value.artworkURL != nil { return true }
    if let missed = value.artworkMissedAt,
       Date().timeIntervalSince(missed) < Self.missRetryInterval {
      return false
    }
    return true
  }

  func recordAlbumArtwork(_ url: URL?, for albumID: String) {
    lock.lock()
    defer { lock.unlock() }
    loadIfNeeded()
    let key = "album:\(albumID)"
    entries[key] = LibraryMetadataOverride(
      album: nil,
      title: nil,
      artist: nil,
      source: "artwork",
      confidence: url == nil ? 0 : 100,
      updatedAt: Date(),
      artworkURL: url?.absoluteString,
      artworkMissedAt: url == nil ? Date() : nil,
      artworkAttempt: Self.artworkAttemptVersion
    )
    persist()
  }

  func recordArtwork(_ url: URL?, for songID: String) {
    lock.lock()
    defer { lock.unlock() }
    loadIfNeeded()
    guard var value = entries[songID] else { return }
    if let url {
      value.artworkURL = url.absoluteString
      value.artworkMissedAt = nil
    } else {
      value.artworkMissedAt = Date()
    }
    value.artworkAttempt = Self.artworkAttemptVersion
    entries[songID] = value
    persist()
  }

  func recordMatch(
    album: String,
    artist: String? = nil,
    source: String,
    confidence: Int,
    for songID: String
  ) {
    lock.lock()
    defer { lock.unlock() }
    loadIfNeeded()
    let previous = entries[songID]
    let cleanArtist = artist?.trimmingCharacters(in: .whitespacesAndNewlines)
    entries[songID] = LibraryMetadataOverride(
      album: album,
      title: nil,
      artist: (cleanArtist?.isEmpty == false) ? cleanArtist : previous?.artist,
      source: source,
      confidence: confidence,
      updatedAt: Date(),
      artworkURL: previous?.artworkURL,
      artworkMissedAt: previous?.artworkMissedAt,
      artworkAttempt: previous?.artworkAttempt
    )
    persist()
  }

  func recordMiss(for songID: String) {
    lock.lock()
    defer { lock.unlock() }
    loadIfNeeded()
    entries[songID] = LibraryMetadataOverride(
      album: nil,
      title: nil,
      artist: nil,
      source: "miss",
      confidence: 0,
      updatedAt: Date(),
      artworkURL: nil,
      artworkMissedAt: nil,
      artworkAttempt: Self.artworkAttemptVersion
    )
    persist()
  }

  private func loadIfNeeded() {
    guard !didLoad else { return }
    didLoad = true
    guard let fileURL,
          let data = try? Data(contentsOf: fileURL)
    else { return }
    entries = (try? JSONDecoder().decode(
      [String: LibraryMetadataOverride].self,
      from: data
    )) ?? [:]
  }

  private func persist() {
    guard let fileURL else { return }
    do {
      try FileManager.default.createDirectory(
        at: fileURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      let data = try JSONEncoder().encode(entries)
      try data.write(to: fileURL, options: .atomic)
    } catch {
      os_log(
        "Failed to persist metadata overrides: %{public}@",
        log: log,
        type: .error,
        error.localizedDescription
      )
    }
  }
}

/// Per-album diagnostics stay within the current task, even during simultaneous account repairs.
@MainActor
final class CoverAttempt {
  enum Issue: Int, CaseIterable {
    case empty, unconfirmed, service, download, write
    var label: String {
      switch self {
      case .empty: "无候选"
      case .unconfirmed: "候选未通过校验或无图"
      case .service: "查询失败"
      case .download: "下载或解码失败"
      case .write: "保存失败"
      }
    }
  }
  @TaskLocal static var current: CoverAttempt?
  private(set) var issue = Issue.empty
  func record(_ value: Issue) {
    if value.rawValue > issue.rawValue { issue = value }
  }
  var totals = [Issue: Int]()
  func finish(success: Bool) {
    if !success { totals[issue, default: 0] += 1 }
    issue = .empty
  }
  var summary: String {
    Issue.allCases.compactMap { key in totals[key].map { key.label + " " + String($0) } }.joined(separator: "，")
  }
}

// MARK: - MetadataBackfillService

/// Fills albums that file and lyric tags could not provide. Matching uses the
/// same strict title/artist/duration identity checks as online lyrics.
@MainActor
public final class MetadataBackfillService {
  public struct BackfillResult: Sendable {
    public let matched: Int
    public let attempted: Int
    public var isEmpty: Bool { attempted == 0 }
  }

  public static let shared = MetadataBackfillService()
  private let log = OSLog(subsystem: "fmusic", category: "MetadataBackfill")
  private var activeTask: Task<BackfillResult, Never>?
  private var pendingRun: (accountInfo: AccountInfo, album: Album?, limit: Int)?

  private init() {}

  public var isRunning: Bool { activeTask != nil }

  /// A retained library can outlive its artwork directory. Recover from downloaded
  /// tracks without contacting a server or starting a full sync on launch.
  @discardableResult
  public func restoreCachedArtwork(accountInfo: AccountInfo) async -> Int {
    let files = CacheFileManager.shared
    do {
      let restored = try await FmusicKit.shared.storage.async.performAndGet { companion -> (Int, Bool) in
        let library = companion.library
        let account = library.getAccount(info: accountInfo)
        let repaired = FileSourceLibraryWriter.repairGroups(account: account, library: library)
        if repaired { FileSourceLibraryWriter.updateDenormalizedValues(account: account, library: library) }
        var count = 0
        for song in library.getCachedSongs(for: account) {
          try Task.checkCancellation()
          guard let path = song.relFilePath, let album = song.album,
                song.chosenCover == nil, album.chosenCover == nil,
                let url = files.getAbsolutefmusicPath(relFilePath: path) else { continue }
          if let image = song.artwork?.imagePath, FileManager.default.fileExists(atPath: image) { continue }
          let original = url.resolvingSymlinksInPath()
          let embedded = FlacTagReader.read(url: original)?.picture ?? MP3TagReader.read(url: original)?.picture
          var cover = embedded.flatMap { ArtworkImageEncoder.isDecodable($0) ? ArtworkImageEncoder.compressedData(from: $0) : nil }
          if cover == nil, song.id.hasPrefix("local_song_") {
            cover = LocalLibraryIndexer.sidecarArtwork(for: original)
              ?? LocalLibraryIndexer.folderArtwork(in: original.deletingLastPathComponent())
          }
          if let cover, FileSourceLibraryWriter.writeTrackCover(cover, song: song, account: account, library: library, files: files) {
            if album.artwork?.imagePath.map({ FileManager.default.fileExists(atPath: $0) }) != true {
              album.artwork = song.artwork
            }
            count += 1
          } else if let image = album.artwork?.imagePath, FileManager.default.fileExists(atPath: image) {
            song.artwork = album.artwork
            count += 1
          }
        }
        return (count, repaired)
      }
      if restored.0 > 0 || restored.1 {
        ArtworkImageLoader.clearCache()
        NotificationCenter.default.post(name: .librarySongsSynced, object: nil)
      }
      return restored.0
    } catch {
      os_log("Cached artwork recovery failed", log: log, type: .error)
      return 0
    }
  }

  @discardableResult
  public func backfill(
    accountInfo: AccountInfo,
    album: Album? = nil,
    limit: Int = 200
  ) async
    -> BackfillResult {
    if let activeTask {
      // Queue one follow-up pass so newly synced songs arriving during an
      // in-flight backfill are not skipped until the next app launch.
      pendingRun = (accountInfo, album, limit)
      let firstResult = await activeTask.value
      guard let next = pendingRun, self.activeTask == nil else {
        return firstResult
      }
      pendingRun = nil
      return await backfill(
        accountInfo: next.accountInfo,
        album: next.album,
        limit: next.limit
      )
    }
    let task = Task { @MainActor [weak self] in
      guard let self else { return BackfillResult(matched: 0, attempted: 0) }
      return await perform(accountInfo: accountInfo, album: album, limit: limit)
    }
    activeTask = task
    defer { activeTask = nil }
    return await task.value
  }

  private func perform(
    accountInfo: AccountInfo,
    album: Album?,
    limit: Int
  ) async
    -> BackfillResult {
    let fmusic = FmusicKit.shared
    guard fmusic.settings.user.isOnlineMode,
          fmusic.networkMonitor.isConnectedToNetwork
    else { return BackfillResult(matched: 0, attempted: 0) }

    let storage = fmusic.storage
    let library = storage.main.library
    let account = library.getAccount(info: accountInfo)
    let songs: [Song]
    if let album {
      songs = album.songs.compactMap(\.asSong)
    } else {
      songs = library.getAlbums(for: account)
        .filter { LibraryHealth.unknown($0.managedObject.name, artist: false) }
        .flatMap(\.songs)
        .compactMap(\.asSong)
    }

    var matched = 0
    var attempted = 0
    var directCovers = 0
    for song in songs {
      if Task.isCancelled || attempted >= limit { break }
      guard !song.managedObject.isDeleted, !song.hasManualMetadata,
            song.album.map({ LibraryHealth.unknown($0.managedObject.name, artist: false) }) == true else { continue }
      let songID = song.id
      if let cached = MetadataOverrideStore.scoped(accountInfo).override(for: songID),
         let title = cached.album, !LibraryHealth.unknown(title, artist: false),
         applyFields(album: title, artist: cached.artist ?? "", to: song, account: account,
                     library: library, replaceDirtyArtist: true) != nil {
        matched += 1
        continue
      }
      if MetadataOverrideStore.scoped(accountInfo).hasFreshMiss(for: songID) { continue }

      attempted += 1
      do { try await PlaybackBandwidth.yieldForPlayback() } catch { break }
      guard !song.managedObject.isDeleted, !song.hasManualMetadata else { continue }
      let attempt = CoverAttempt()
      let result = await CoverAttempt.$current.withValue(attempt) {
        await OnlineLyricsService.shared.matchMetadata(for: song)
      }
      guard !Task.isCancelled, !song.managedObject.isDeleted, song.id == songID,
            !song.hasManualMetadata, song.album.map({ LibraryHealth.unknown($0.managedObject.name, artist: false) }) == true else { continue }
      guard let match = result,
            let resolvedArtist = apply(
              match,
              to: song,
              account: account,
              library: library,
              replaceDirtyArtist: true
            )
      else {
        if attempt.issue != .service { MetadataOverrideStore.scoped(accountInfo).recordMiss(for: songID) }
        continue
      }
      MetadataOverrideStore.scoped(accountInfo).recordMatch(
        album: match.album,
        artist: resolvedArtist,
        source: match.source.rawValue,
        confidence: match.score,
        for: songID
      )
      matched += 1
      if let release = song.album, release.artwork?.imagePath == nil, song.chosenCover == nil {
        for url in match.artworkURLs {
          if await applyArtwork(url, to: release, account: account, accountInfo: accountInfo,
                                library: library, onlyIfMissing: true) {
            MetadataOverrideStore.scoped(accountInfo).recordAlbumArtwork(url, for: release.id)
            directCovers += 1
            break
          }
        }
      }
    }

    let artworkAdded = await CoverAttempt.$current.withValue(CoverAttempt()) {
      await fillMissingArtwork(accountInfo: accountInfo, account: account, library: library, limit: limit)
    }

    if matched > 0 || artworkAdded > 0 {
      if directCovers + artworkAdded > 0 { ArtworkImageLoader.clearCache() }
      FileSourceLibraryWriter.updateDenormalizedValues(account: account, library: library)
      library.saveContext()
      NotificationCenter.default.post(name: .librarySongsSynced, object: nil)
    }

    let lyricsAdded = await fillMissingLyrics(
      account: account,
      library: library,
      limit: min(limit, 40)
    )
    if lyricsAdded > 0 {
      library.saveContext()
      NotificationCenter.default.post(name: .librarySongsSynced, object: nil)
    }
    os_log(
      "Metadata backfill finished: %d matched, %d attempted, %d covers, %d lyrics",
      log: log,
      type: .info,
      matched,
      attempted,
      artworkAdded + directCovers,
      lyricsAdded
    )
    return BackfillResult(matched: matched, attempted: attempted)
  }

  /// Automatically backfills online lyrics in the background: fills songs with
  /// no lyrics first, then upgrades local line-timed LRC tracks to online
  /// word-timed lyrics (YRC/QRC/KRC) while preserving local LRC as fallback.
  private func fillMissingLyrics(
    account: Account,
    library: LibraryStorage,
    limit: Int
  ) async
    -> Int {
    guard limit > 0 else { return 0 }
    var matched = 0
    var attempted = 0
    // Missing lyrics first. Fetch only IDs off the UI thread and stop probing files at the budget.
    let storage = FmusicKit.shared.storage
    let owner = account.managedObject.objectID
    for missing in [true, false] {
      guard attempted < limit, !Task.isCancelled else { break }
      guard let ids = try? await storage.async.performAndGet(body: { db in
        try db.library.lyricCandidateIDs(for: db.library.getAccount(managedObjectId: owner), missing: missing)
      }) else { break }
      for (index, id) in ids.enumerated() {
        if attempted >= limit || Task.isCancelled { break }
        if index.isMultiple(of: 16) { await Task.yield() }
        guard !account.managedObject.isDeleted,
              let object = try? storage.main.context.existingObject(with: id) as? SongMO,
              !object.isDeleted, object.account == account.managedObject else { continue }
        let song = Song(managedObject: object)
        guard OnlineLyricsService.shared.canMatchLyrics(for: song) else { continue }
        do { try await PlaybackBandwidth.yieldForPlayback() } catch { return matched }
        guard !object.isDeleted, !account.managedObject.isDeleted else { continue }
        attempted += 1
        if await OnlineLyricsService.shared.matchLyrics(for: song) { matched += 1 }
      }
    }
    return matched
  }

  /// Force-rematches online metadata (album, artist, cover, and missing lyrics)
  /// for a single song using the same release identity as a file scan.
  @discardableResult
  public func rematchMetadata(for song: Song, accountInfo: AccountInfo) async -> Bool {
    let fmusic = FmusicKit.shared
    guard fmusic.settings.user.isOnlineMode,
          fmusic.networkMonitor.isConnectedToNetwork
    else { return false }

    let library = fmusic.storage.main.library
    let account = library.getAccount(info: accountInfo)
    var changed = false

    if let match = await OnlineLyricsService.shared.matchMetadata(
      for: song,
      ignoreExistingAlbum: true
    ),
      let resolvedArtist = apply(
        match,
        to: song,
        account: account,
        library: library,
        replaceDirtyArtist: true,
        forceReplaceArtist: true
      ) {
      MetadataOverrideStore.scoped(accountInfo).recordMatch(
        album: match.album,
        artist: resolvedArtist,
        source: match.source.rawValue,
        confidence: match.score,
        for: song.id
      )
      changed = true
      if let targetAlbum = song.album {
        for artworkURL in match.artworkURLs {
          if await applyArtwork(
            artworkURL,
            to: targetAlbum,
            account: account,
            accountInfo: accountInfo,
            library: library,
            overwriteArtistArtwork: true
          ) {
            MetadataOverrideStore.scoped(accountInfo).recordAlbumArtwork(artworkURL, for: targetAlbum.id)
            MetadataOverrideStore.scoped(accountInfo).recordArtwork(artworkURL, for: song.id)
            break
          }
        }
      }
    } else if let album = song.album, !LibraryHealth.unknown(album.managedObject.name, artist: false) {
      let artworkURLs = await OnlineLyricsService.shared.matchArtworkURLs(
        for: song,
        expectedAlbum: album.managedObject.name
      )
      for artworkURL in artworkURLs {
        if await applyArtwork(
          artworkURL,
          to: album,
          account: account,
          accountInfo: accountInfo,
          library: library,
          overwriteArtistArtwork: true
        ) {
          MetadataOverrideStore.scoped(accountInfo).recordAlbumArtwork(artworkURL, for: album.id)
          MetadataOverrideStore.scoped(accountInfo).recordArtwork(artworkURL, for: song.id)
          changed = true
          break
        }
      }
    }

    if !OnlineLyricsService.shared.hasWordTimedLyrics(for: song) {
      if await OnlineLyricsService.shared.matchLyrics(for: song, force: true) {
        changed = true
      }
    }

    if changed {
      ArtworkImageLoader.clearCache()
      FileSourceLibraryWriter.updateDenormalizedValues(account: account, library: library)
      library.saveContext()
      NotificationCenter.default.post(name: .librarySongsSynced, object: nil)
    }
    return changed
  }

  /// Force-rematches the online cover for a single album, replacing any
  /// previously downloaded or embedded cover. If no online match is available
  /// and the existing cover is non-standard, normalizes the local cover instead.
  @discardableResult
  public func rematchArtwork(for album: Album, accountInfo: AccountInfo) async -> Bool {
    let fmusic = FmusicKit.shared
    guard !album.managedObject.isDeleted, album.chosenCover == nil else { return false }
    if LibraryHealth.unknown(album.managedObject.name, artist: false) {
      var anyMatched = false
      for song in Array(album.songs.compactMap(\.asSong).prefix(20)) {
        if await rematchMetadata(for: song, accountInfo: accountInfo) {
          anyMatched = true
        }
      }
      return anyMatched
    }
    let candidateSongs = Array(album.songs.compactMap(\.asSong).prefix(3))
    guard !candidateSongs.isEmpty else { return false }
    let library = fmusic.storage.main.library
    let account = library.getAccount(info: accountInfo)
    let existingPath = album.artwork?.imagePath
    let hasNonStandardLocalCover = existingPath.map { !Self.hasStandardSquareCover(atPath: $0) }
      ?? false

    if fmusic.settings.user.isOnlineMode,
       fmusic.networkMonitor.isConnectedToNetwork {
      for candidateSong in candidateSongs {
        let artworkURLs = await OnlineLyricsService.shared.matchArtworkURLs(
          for: candidateSong,
          expectedAlbum: album.managedObject.name
        )
        for artworkURL in artworkURLs {
          if await applyArtwork(
            artworkURL,
            to: album,
            account: account,
            accountInfo: accountInfo,
            library: library,
            overwriteArtistArtwork: true
          ) {
            MetadataOverrideStore.scoped(accountInfo).recordAlbumArtwork(artworkURL, for: album.id)
            MetadataOverrideStore.scoped(accountInfo).recordArtwork(artworkURL, for: candidateSong.id)
            ArtworkImageLoader.clearCache()
            FileSourceLibraryWriter.updateDenormalizedValues(account: account, library: library)
            library.saveContext()
            NotificationCenter.default.post(name: .librarySongsSynced, object: nil)
            return true
          }
        }
      }
    }

    if hasNonStandardLocalCover,
       let existingPath,
       normalizeExistingArtwork(
         atPath: existingPath,
         for: album,
         account: account,
         accountInfo: accountInfo,
         library: library,
         overwriteArtistArtwork: true
       ) {
      MetadataOverrideStore.scoped(accountInfo).recordAlbumArtwork(nil, for: album.id)
      ArtworkImageLoader.clearCache()
      FileSourceLibraryWriter.updateDenormalizedValues(account: account, library: library)
      library.saveContext()
      NotificationCenter.default.post(name: .librarySongsSynced, object: nil)
      return true
    }
    return false
  }

  /// Fetches covers for albums with missing or non-standard (non-square / tiny)
  /// artwork. For non-standard covers, tries online metadata matching for a
  /// standard square cover first, and falls back to center-cropping / scaling
  /// the existing local cover so every album tile stays visually uniform.
  public func repairCovers(for info: AccountInfo) async -> (local: Int, online: Int, details: String) {
    let local = await restoreCachedArtwork(accountInfo: info)
    let kit = FmusicKit.shared
    guard kit.settings.user.isOnlineMode, kit.networkMonitor.isConnectedToNetwork else { return (local, 0, "当前离线，未查询网络来源。") }
    let library = kit.storage.main.library
    let report = CoverAttempt()
    let count = await CoverAttempt.$current.withValue(report) {
      await fillMissingArtwork(accountInfo: info, account: library.getAccount(info: info),
                               library: library, limit: .max, repairOnly: true)
    }
    if count > 0 {
      library.saveContext()
      ArtworkImageLoader.clearCache()
      NotificationCenter.default.post(name: .librarySongsSynced, object: nil)
    }
    return (local, count, report.summary)
  }

  private func fillMissingArtwork(
    accountInfo: AccountInfo,
    account: Account,
    library: LibraryStorage,
    limit: Int, repairOnly: Bool = false
  ) async
    -> Int {
    var added = 0
    var attempted = 0
    for album in library.getAlbums(for: account) {
      if attempted >= limit || Task.isCancelled { break }
      guard !album.managedObject.isDeleted, album.chosenCover == nil else { continue }
      if LibraryHealth.unknown(album.managedObject.name, artist: false), album.songs.count != 1 { continue }
      let songs = album.songs.compactMap(\.asSong)
      guard let song = songs.first else { continue }
      let existingPath = album.artwork?.imagePath.flatMap {
        FileManager.default.fileExists(atPath: $0) ? $0 : nil
      }
      if let existingPath, ArtworkImageEncoder.pixelSize(atPath: existingPath) != nil, let albumArtwork = album.artwork {
        for s in songs where s.artwork?.managedObject != albumArtwork.managedObject &&
          s.artwork?.imagePath.map({ FileManager.default.fileExists(atPath: $0) }) != true {
          s.artwork = albumArtwork
          added += 1
        }
        // A non-square embedded or folder cover is still valid.
        continue
      }
      let shouldAttempt = repairOnly
        || MetadataOverrideStore.scoped(accountInfo).shouldAttemptAlbumArtwork(for: album.id)
        || songs.contains { MetadataOverrideStore.scoped(accountInfo).shouldAttemptArtwork(for: $0.id) }
      guard shouldAttempt else { continue }
      attempted += 1

      var matchedURL: URL?
      var matchedSong = song
      let candidates = songs.filter { $0.chosenCover == nil }.prefix(3)
      guard !candidates.isEmpty else { continue }
      var tried = Set<URL>()
      for source in ReleaseLookup.order {
        for candidateSong in candidates {
          if Task.isCancelled || matchedURL != nil { break }
          do { try await PlaybackBandwidth.yieldForPlayback() } catch { break }
          guard !album.managedObject.isDeleted, !candidateSong.managedObject.isDeleted,
                candidateSong.album?.objectID == album.objectID, album.chosenCover == nil else { continue }
          let artworkURLs = await OnlineLyricsService.shared.matchArtworkURLs(
            for: candidateSong,
            expectedAlbum: album.managedObject.name, onlySource: source
          )
          for artworkURL in artworkURLs where tried.insert(artworkURL).inserted {
            guard !Task.isCancelled, !candidateSong.managedObject.isDeleted,
                  candidateSong.album?.objectID == album.objectID else { break }
            if await applyArtwork(
              artworkURL,
              to: album,
              account: account,
              accountInfo: accountInfo,
              library: library,
              onlyIfMissing: true
            ) {
              matchedURL = artworkURL
              matchedSong = candidateSong
              break
            }
          }
        }
        if matchedURL != nil { break }
      }

      if Task.isCancelled { break }
      let transient = (CoverAttempt.current?.issue.rawValue ?? 0) >= CoverAttempt.Issue.service.rawValue
      CoverAttempt.current?.finish(success: matchedURL != nil)
      // A service outage or disk error must not suppress a future sync for seven days.
      if transient && matchedURL == nil { continue }
      if let matchedURL {
        MetadataOverrideStore.scoped(accountInfo).recordAlbumArtwork(matchedURL, for: album.id)
        MetadataOverrideStore.scoped(accountInfo).recordArtwork(matchedURL, for: matchedSong.id)
        added += 1
        continue
      }

      MetadataOverrideStore.scoped(accountInfo).recordAlbumArtwork(nil, for: album.id)
      MetadataOverrideStore.scoped(accountInfo).recordArtwork(nil, for: song.id)
    }
    return added
  }

  private func applyArtwork(
    _ url: URL,
    to album: Album,
    account: Account,
    accountInfo: AccountInfo,
    library: LibraryStorage,
    overwriteArtistArtwork: Bool = false,
    onlyIfMissing: Bool = false
  ) async
    -> Bool {
    guard !album.managedObject.isDeleted, album.chosenCover == nil else { return false }
    let originalID = album.id
    let originalName = album.name
    guard let data = await Self.downloadArtwork(url) else {
      CoverAttempt.current?.record(.download)
      return false
    }
    guard !Task.isCancelled, !album.managedObject.isDeleted,
          album.id == originalID, album.name == originalName, album.chosenCover == nil,
          FmusicKit.shared.storage.settings.accounts.allAccounts.contains(accountInfo),
          !account.managedObject.isDeleted, album.managedObject.account == account.managedObject
    else { return false }
    let size = ArtworkImageEncoder.pixelSize(from: data)
    let isStandard = size.map(ArtworkImageEncoder.isStandardSquareCover) ?? false
    if onlyIfMissing, let path = album.artwork?.imagePath, ArtworkImageEncoder.pixelSize(atPath: path) != nil {
      return false
    }
    let encoded = isStandard
      ? Self.resizedArtwork(data)
      : ArtworkImageEncoder.normalizedSquareData(from: data)
    guard let encoded else { CoverAttempt.current?.record(.download); return false }
    let stored = storeArtworkData(
      encoded,
      to: album,
      account: account,
      accountInfo: accountInfo,
      library: library,
      overwriteArtistArtwork: overwriteArtistArtwork
    )
    if !stored { CoverAttempt.current?.record(.write) }
    return stored
  }

  private func normalizeExistingArtwork(
    atPath path: String,
    for album: Album,
    account: Account,
    accountInfo: AccountInfo,
    library: LibraryStorage,
    overwriteArtistArtwork: Bool = false
  )
    -> Bool {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let normalized = ArtworkImageEncoder.normalizedSquareData(from: data)
    else { return false }
    return storeArtworkData(
      normalized,
      to: album,
      account: account,
      accountInfo: accountInfo,
      library: library,
      overwriteArtistArtwork: overwriteArtistArtwork
    )
  }

  private func storeArtworkData(
    _ encoded: Data,
    to album: Album,
    account: Account,
    accountInfo: AccountInfo,
    library: LibraryStorage,
    overwriteArtistArtwork: Bool = false, files: CacheFileManager = .shared
  )
    -> Bool {
    guard !album.managedObject.isDeleted, album.chosenCover == nil else { return false }
    let remoteInfo = ArtworkRemoteInfo(id: album.id, type: "album")
    let artwork = library.getArtwork(for: account, remoteInfo: remoteInfo)
      ?? library.createArtwork(account: account)
    artwork.remoteInfo = remoteInfo
    guard let relFilePath = files.createRelPath(
      for: remoteInfo,
      account: accountInfo
    ),
      let absoluteFilePath = files
      .getAbsolutefmusicPath(relFilePath: relFilePath)
    else { return false }
    files
      .createDirectoryIfNeeded(at: absoluteFilePath.deletingLastPathComponent())
    do {
      try files.writeDataExcludedFromBackup(
        data: encoded,
        to: absoluteFilePath,
        accountInfo: accountInfo
      )
    } catch {
      return false
    }
    artwork.relFilePath = relFilePath
    artwork.status = .CustomImage
    album.artwork = artwork
    if overwriteArtistArtwork || album.artist?.artwork?.imagePath == nil {
      album.artist?.artwork = artwork
    }
    for track in album.songs where track.chosenCover == nil && track.artwork?.remoteInfo.type != "trackCover" { track.artwork = artwork }
    return true
  }

  private static func hasStandardSquareCover(atPath path: String) -> Bool {
    guard let size = ArtworkImageEncoder.pixelSize(atPath: path) else { return false }
    return ArtworkImageEncoder.isStandardSquareCover(size)
  }

  private static func sameAlbum(_ lhs: String, _ rhs: String?) -> Bool {
    guard let rhs else { return false }
    let left = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
    let right = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
    return !left.isEmpty && left.compare(right, options: .caseInsensitive) == .orderedSame
  }

  private static let artworkRequests = ArtworkRequests<URL, Data>()

  public static func downloadArtwork(_ url: URL) async -> Data? {
    guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
      return nil
    }
    var secureURL = url
    if scheme == "http", var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
      components.scheme = "https"
      secureURL = components.url ?? url
    }
    let target = secureURL
    return await artworkRequests.value(for: target) {
      await fetchArtwork(target)
    }
  }

  private static func fetchArtwork(_ secureURL: URL) async -> Data? {
    var request = URLRequest(url: secureURL)
    request.timeoutInterval = 12
    request.setValue("image/*", forHTTPHeaderField: "Accept")
    request.setValue(
      "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
      forHTTPHeaderField: "User-Agent"
    )
    guard let (data, response) = try? await artworkSession.data(for: request),
          let http = response as? HTTPURLResponse,
          (200 ..< 300).contains(http.statusCode),
          data.count <= 12 * 1024 * 1024
    else { return nil }
    return data
  }

  /// The shared artwork path always ends in `.png`; ImageIO and UIImage sniff
  /// the bytes, so storing JPEG here keeps covers small without changing paths.
  private static func resizedArtwork(_ data: Data) -> Data? {
    ArtworkImageEncoder.encodedData(from: data)
  }

  private static let artworkSession: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 12
    configuration.timeoutIntervalForResource = 20
    configuration.httpMaximumConnectionsPerHost = 2
    return URLSession(configuration: configuration)
  }()

  public func editTrack(_ song: Song, fields: TrackFields?) throws {
    guard !song.managedObject.isDeleted, let account = song.account else { throw CocoaError(.fileNoSuchFile) }
    let info = account.info
    let original = LibraryPreferences.edit(info, song.id)?.original
      ?? TrackFields(title: song.title, artist: song.artistDisplay ?? "Unknown Artist",
                     album: song.album?.name ?? "Unknown Album", year: song.year)
    let value = fields ?? original
    let library = FmusicKit.shared.storage.main.library
    guard !value.title.isEmpty, !value.artist.isEmpty, !value.album.isEmpty,
          (0...9999).contains(value.year),
          applyFields(album: value.album, artist: value.artist, to: song, account: account,
                      library: library, forceReplaceArtist: true) != nil,
          let album = song.album else { throw CocoaError(.validationMissingMandatoryProperty) }
    song.title = value.title
    song.year = value.year
    let key = LibraryPreferences.key(info, "edit", song.id)
    let encoded: Data?
    if fields != nil {
      let edit = TrackEdit(original: original, fields: value, albumID: album.id, albumArtist: album.artist?.name)
      encoded = try JSONEncoder().encode(edit)
    } else {
      encoded = nil
    }
    FileSourceLibraryWriter.updateDenormalizedValues(account: account, library: library)
    try FmusicKit.shared.storage.main.context.save()
    UserDefaults.standard.set(encoded, forKey: key)
    NotificationCenter.default.post(name: .librarySongsSynced, object: nil)
  }

  private func apply(
    _ match: OnlineMetadataMatch,
    to song: Song, account: Account, library: LibraryStorage,
    replaceDirtyArtist: Bool = false, forceReplaceArtist: Bool = false
  ) -> String? {
    guard !Task.isCancelled, !song.managedObject.isDeleted, !song.hasManualMetadata,
          song.account?.info == account.info,
          FmusicKit.shared.storage.settings.accounts.allAccounts.contains(account.info) else { return nil }
    return applyFields(album: match.album, artist: match.artist, to: song, account: account,
                       library: library, replaceDirtyArtist: replaceDirtyArtist, forceReplaceArtist: forceReplaceArtist)
  }

  func applyFields(
    album: String, artist: String,
    to song: Song,
    account: Account,
    library: LibraryStorage,
    replaceDirtyArtist: Bool = false,
    forceReplaceArtist: Bool = false
  )
    -> String? {
    guard let scope = Self.idScope(for: song) else { return nil }
    let albumName = album.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !albumName.isEmpty else { return nil }

    let oldAlbum = song.album
    let oldArtist = song.artist
    let formerPerformers = song.performers

    var resolvedArtistName: String?
    let currentArtistName = song.artistDisplay?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let isDirtyArtist = currentArtistName.isEmpty
      || currentArtistName == "Unknown Artist"
      || currentArtistName == "未知艺人"
      || currentArtistName.contains("[")
      || currentArtistName.contains("(")
      || currentArtistName.contains("【")
    let candidateArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
    if !candidateArtist.isEmpty, (forceReplaceArtist || (replaceDirtyArtist && isDirtyArtist)) {
      let known = library.getArtists(for: account)
      let credits = ArtistCredits(candidateArtist)
      credits.assign(to: song) { name in
        if let existing = known.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
          return existing
        }
        let created = library.createArtist(account: account)
        created.id = FileSourceLibraryWriter.stableID(prefix: "\(scope)_artist_", value: name.lowercased())
        created.name = name
        created.remoteStatus = .available
        return created
      }
      resolvedArtistName = credits.display
    }

    // Keep a tagged compilation together when correcting a guest performer's metadata.
    let sameTitle = oldAlbum?.managedObject.name?.caseInsensitiveCompare(albumName) == .orderedSame
    let compilationArtist = sameTitle && oldAlbum?.artist?.objectID != oldArtist?.objectID
      ? oldAlbum?.artist : nil
    let albumKey = FileSourceLibraryWriter.albumKey(
      albumName: albumName,
      artist: song.artistDisplay ?? candidateArtist, albumArtist: compilationArtist?.name,
      directory: ((song.url ?? "") as NSString).deletingLastPathComponent
    )
    let albumID = sameTitle && oldArtist?.objectID == song.artist?.objectID
      ? oldAlbum?.id ?? FileSourceLibraryWriter.albumID(scope: scope, key: albumKey)
      : FileSourceLibraryWriter.albumID(scope: scope, key: albumKey)
    let album: Album
    if let existing = library.getAlbum(
      for: account,
      id: albumID,
      isDetailFaultResolution: false
    ) {
      album = existing
    } else {
      let created = library.createAlbum(account: account)
      created.id = albumID
      created.name = albumName
      created.remoteStatus = .available
      created.isSongsMetaDataSynced = true
      album = created
    }
    if album.artist == nil || album.artist?.managedObject.name == "Unknown Artist" {
      album.artist = compilationArtist ?? song.artist
    }
    if album.artwork == nil, let oldAlbum, LibraryHealth.unknown(oldAlbum.managedObject.name, artist: false),
       oldAlbum.id == FileSourceLibraryWriter.isolatedID(scope, song.id) {
      album.artwork = song.artwork ?? oldAlbum.artwork
    }
    song.album = album
    if song.artwork?.remoteInfo.type == "trackCover" {
      if album.artwork == nil { album.artwork = song.artwork }
    } else if let albumArtwork = album.artwork, albumArtwork.relFilePath != nil {
      song.artwork = albumArtwork
    } else if let oldAlbum, LibraryHealth.unknown(oldAlbum.managedObject.name, artist: false) {
      song.artwork = nil
    }

    if let oldAlbum, oldAlbum.managedObject.objectID != album.managedObject.objectID {
      if LibraryHealth.unknown(oldAlbum.managedObject.name, artist: false) {
        oldAlbum.artwork = nil
      }
      if oldAlbum.songs.isEmpty {
        library.deleteAlbum(album: oldAlbum)
      }
    }
    for former in formerPerformers where !former.isFavorite &&
      former.managedObject.creditedSongs?.isEmpty != false &&
      former.managedObject.songs?.count ?? 0 == 0 &&
      former.managedObject.albums?.count ?? 0 == 0 {
      library.deleteArtist(artist: former)
    }

    return resolvedArtistName ?? song.artistDisplay
  }

  private static func idScope(for song: Song) -> String? {
    if song.id.hasPrefix("opened") { return "opened" }
    if let album = song.album {
      if album.id.hasPrefix("webdav_album_") { return "webdav" }
      if album.id.hasPrefix("local_album_") { return "local" }
    }
    if song.id.hasPrefix("webdav_song_") { return "webdav" }
    if song.id.hasPrefix("local_song_") { return "local" }
    return nil
  }
}
