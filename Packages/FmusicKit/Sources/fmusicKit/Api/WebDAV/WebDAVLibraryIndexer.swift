//
//  WebDAVLibraryIndexer.swift
//  fmusicKit
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//

import AVFoundation
import CoreData
import Foundation
import os.log

// MARK: - WebDAVFileItem

private struct WebDAVFileItem: Sendable {
  let remotePath: String
  let songID: String
  let albumID: String
  let title: String
  let artistName: String
  let albumArtistName: String?
  let albumName: String
  let genreName: String?
  let year: Int
  let track: Int
  let duration: Int
  let size: Int
  let bitrate: Int
  let replayGain: Float
  let contentType: String
  var stagedArtwork: URL?
  var artwork: Data? {
    stagedArtwork.flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
  }
  let lyrics: String?
  let addedDate: Date
}

// MARK: FileSourceMediaItem

extension WebDAVFileItem: FileSourceMediaItem {
  var playablePath: String { remotePath }
  var localFileURL: URL? { nil }
  var idScope: String { "webdav" }
}

// MARK: - WebDAVExistingFileInfo

struct WebDAVExistingFileInfo: Sendable {
  let size: Int
  let lastModified: Date
  var missingArtwork = false
}

// MARK: - WebDAVLibraryIndexer

@MainActor
final class WebDAVLibraryIndexer: LibrarySyncer {
  nonisolated private static let audioExtensions: Set<String> = [
    "flac", "mp3", "m4a", "mp4", "aac", "wav", "aiff", "aif", "ogg", "oga", "opus",
  ]
  nonisolated private static let maximumEntryCount = 100_000
  /// Bump when indexing or metadata parsing changes so unchanged files are re-read once.
  nonisolated private static let indexVersion = 8
  nonisolated private static let metadataFetchConcurrency = 6

  private let accountObjectId: NSManagedObjectID
  private let accountInfo: AccountInfo
  private let storage: PersistentStorage
  private let credentials: LoginCredentials?
  private let log = OSLog(subsystem: "fmusic", category: "WebDAVLibraryIndexer")

  init(account: Account, storage: PersistentStorage, credentials: LoginCredentials?) {
    self.accountObjectId = account.managedObject.objectID
    self.accountInfo = account.info
    self.storage = storage
    self.credentials = credentials
  }

  /// Account-scoped single-flight map so `LibraryResyncService.resetMeta` creating a
  /// new indexer instance cannot launch a second overlapping WebDAV sync for the same account.
  private static var activeIndexTasks = [AccountInfo: Task<(), Error>]()

  static func cancelIndexing(for account: AccountInfo) {
    activeIndexTasks[account]?.cancel()
  }

  func syncInitial(statusNotifyier: SyncCallbacks?) async throws {
    try Task.checkCancellation()
    if let existingTask = Self.activeIndexTasks[accountInfo] {
      try await existingTask.value
      try Task.checkCancellation()
      return
    }
    let accountInfo = accountInfo
    let indexTask = Task {
      try await performIndexing(statusNotifyier: statusNotifyier)
    }
    Self.activeIndexTasks[accountInfo] = indexTask
    defer { Self.activeIndexTasks.removeValue(forKey: accountInfo) }
    try await withTaskCancellationHandler {
      try await indexTask.value
      try Task.checkCancellation()
    } onCancel: {
      indexTask.cancel()
    }
  }

  func requestSimilarSongs(song: Song, count: Int) async throws -> [Song] {
    let account = storage.main.library.getAccount(info: accountInfo)
    return storage.main.library.getSimilarSongs(for: account, to: song, count: count)
  }

  private nonisolated static func catalog(_ entries: [WebDAVEntry]) async
    -> (files: [String: WebDAVEntry], audio: [WebDAVEntry]) {
    var files = [String: WebDAVEntry]()
    for entry in entries where !entry.isDirectory { files[entry.relativePath] = entry }
    return (files, files.values.filter { audioExtensions.contains($0.fileExtension) })
  }

  private func performIndexing(statusNotifyier: SyncCallbacks?) async throws {
    try Task.checkCancellation()
    let syncStart = Date()
    guard let credentials,
          let baseURL = URL(string: credentials.activeBackendServerUrl)
    else { throw WebDAVError.invalidBaseURL }
    let client = WebDAVClient(baseURL: baseURL, credentials: credentials)

    os_log("WebDAV indexing started", log: log, type: .info)
    let cacheFileManager = CacheFileManager.shared
    let indexURL = cacheFileManager.getOrCreateAbsoluteAccountDirectory(for: accountInfo)?
      .appendingPathComponent("webdav-index-v1.plist")
    let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: staging) }
    let initial = (statusNotifyier as? LibrarySyncProgressBridge)?.batchSaved != nil
    let resumeURL = indexURL?.deletingLastPathComponent().appendingPathComponent("import-webdav-v8.plist")
    let resume = initial ? await Task.detached { WebDAVScanIndex.load(from: resumeURL) }.value : WebDAVScanIndex()
    let accountObjectId = accountObjectId
    let accountInfo = accountInfo
    let previousVersion = storage.settings.accounts.getSetting(accountInfo).read.libraryIndexVersion
    let (existingFiles, knownPaths) = try await storage.async.performAndGet { asyncCompanion in
      let account = asyncCompanion.library.getAccount(managedObjectId: accountObjectId)
      var result = [String: WebDAVExistingFileInfo]()
      var missingByAlbum = [String: Bool]()
      var paths = Set<String>()
      for song in asyncCompanion.library.getSongs(for: account) {
        guard song.id.hasPrefix("webdav_song_"), let path = song.url else { continue }
        if !song.isSavedOffline { paths.insert(path) }
        // Re-read legacy album-only covers once to recover independent embedded artwork.
        guard resume.audio[path] != nil || previousVersion == Self.indexVersion
        else { continue }
        guard song.album?.id.hasPrefix("webdav_album_v2_") == true,
              let url = song.url, let addedDate = song.addedDate else { continue }
        guard let album = song.album else { continue }
        if missingByAlbum[album.id] == nil {
          if album.chosenCover != nil { missingByAlbum[album.id] = false }
          else {
            missingByAlbum[album.id] = album.artwork?.imagePath.map {
              !FileManager.default.fileExists(atPath: $0)
            } ?? false
          }
        }
        result[url] = WebDAVExistingFileInfo(
          size: song.size, lastModified: addedDate, missingArtwork: missingByAlbum[album.id] == true
        )
      }
      return (result, paths)
    }

    var checkpoint = resume
    var preview = [String: WebDAVEntry]()
    var previewDone = !initial || !knownPaths.isEmpty || !existingFiles.isEmpty || !resume.audio.isEmpty
    var previewSaved = false
    let (entries, reachedEntryLimit) = try await Self.enumerate(client: client, limit: Self.maximumEntryCount) { response in
      guard !previewDone else { return }
      for file in response where !file.isDirectory && Self.audioExtensions.contains(file.fileExtension) {
        preview[file.relativePath] = file
        if preview.count == 6 { break }
      }
      guard preview.count == 6 else { return }
      previewDone = true
      let sample = Array(preview.values)
      let results = await Self.readBatch(sample, baseIndex: 0, attachments: nil, staging: staging, client: client)
      let tracks = results.compactMap { $0.1 }
      guard tracks.count == sample.count else { return }
      var first = InitialImportBatches()
      try await first.flush(tracks, hasMore: true, callbacks: statusNotifyier, storage: self.storage,
                            id: accountObjectId, info: accountInfo)
      guard first.saved > 0 else { return }
      previewSaved = true
      for track in tracks {
        checkpoint.audio[track.remotePath] = preview[track.remotePath].map(WebDAVScanIndex.Version.init)
        if track.stagedArtwork != nil { checkpoint.embeddedCovers.insert(track.remotePath) }
      }
      try await checkpoint.persist(at: resumeURL)
    }
    try Task.checkCancellation()
    let (filesByPath, audioFiles) = await Self.catalog(entries)
    statusNotifyier?.notifySyncStarted(ofType: .song, totalCount: audioFiles.count)
    var existing = existingFiles
    if previewSaved {
      for (path, file) in preview where checkpoint.audio[path] != nil {
        existing[path] = WebDAVExistingFileInfo(size: file.size, lastModified: file.lastModified ?? .distantPast)
      }
    }
    let plan = try await Self.planScan(
      audioFiles, files: filesByPath, existing: existing, indexURL: indexURL, checkpoint: checkpoint,
      client: client, staging: staging, complete: !reachedEntryLimit
    )
    try Task.checkCancellation()
    var report = WebDAVReport()
    report.partialRetry = WebDAVReport.retry != nil
    report.failures = plan.attachments.failures
    report.truncated = reachedEntryLimit
    report.lyrics = plan.attachments.lyrics.count
    report.covers = plan.attachments.covers.count
    let filesToRead = plan.audio
    let previewCount = previewSaved ? preview.keys.filter { !plan.needsRead.contains($0) }.count : 0
    report.added += previewCount
    report.skipped = max(0, audioFiles.count - filesToRead.count - previewCount)
    statusNotifyier?.notifyParsedObjects(ofType: .song, count: audioFiles.count - filesToRead.count)
    os_log(
      "WebDAV index: %d unchanged, %d audio reads, %d lyrics, %d covers, %d failed attachments",
      log: log, type: .info, audioFiles.count - filesToRead.count, filesToRead.count,
      plan.attachments.lyrics.count, plan.attachments.covers.count, plan.attachments.failed
    )

    if WebDAVReport.retry == nil, filesToRead.isEmpty, !plan.attachments.changed, plan.attachments.failed == 0,
       !reachedEntryLimit, !audioFiles.isEmpty, existingFiles.count == audioFiles.count,
       plan.previous.audio.count == audioFiles.count, plan.previous.complete,
       audioFiles.allSatisfy({ plan.previous.audio[$0.relativePath] != nil }) {
      try Task.checkCancellation()
      report.save(accountInfo)
      Task { @MainActor [accountInfo] in
        await MetadataBackfillService.shared.backfill(accountInfo: accountInfo)
      }
      return
    }

    var batches = InitialImportBatches()
    var items = [WebDAVFileItem]()
    var successful = Set<String>()
    var artworkAlbumIDs = Set<String>()
    var embeddedCovers = plan.previous.embeddedCovers
    var start = 0
    while start < filesToRead.count {
      try Task.checkCancellation()
      let width = try await PlaybackBandwidth.batchSize(Self.metadataFetchConcurrency)
      let end = min(start + width, filesToRead.count)
      let batch = Array(filesToRead[start ..< end])
      let results = await Self.readBatch(batch, baseIndex: start, attachments: plan.attachments,
                                         staging: staging, client: client)
      for (index, result, reason) in results {
        let path = filesToRead[index].relativePath
        guard let item = result else {
          report.failures.append(.init(path: path, reason: reason, key: path, kind: "audio"))
          continue
        }
        if !knownPaths.contains(path) && existingFiles[path] == nil { report.added += 1 }
        else { report.updated += 1 }
        if item.stagedArtwork != nil { embeddedCovers.insert(item.remotePath) }
        else { embeddedCovers.remove(item.remotePath) }
        if item.stagedArtwork != nil { artworkAlbumIDs.insert(item.albumID) }
        successful.insert(path)
        items.append(item)
      }
      statusNotifyier?.notifyParsedObjects(ofType: .song, count: results.count)
      let before = batches.saved
      try await batches.flush(items, hasMore: end < filesToRead.count, callbacks: statusNotifyier,
                              storage: storage, id: accountObjectId, info: accountInfo)
      if batches.saved > before {
        for item in items {
          checkpoint.audio[item.remotePath] = filesByPath[item.remotePath].map(WebDAVScanIndex.Version.init)
        }
        checkpoint.embeddedCovers = embeddedCovers
        items.removeAll()
        try await checkpoint.persist(at: resumeURL)
      }
      start = end
    }

    let failedReads = filesToRead.count - successful.count + plan.attachments.failed
    let activeSongPaths = Set(audioFiles.map(\.relativePath))
    let missing = knownPaths.subtracting(activeSongPaths)
    if WebDAVReport.retry == nil, !reachedEntryLimit, failedReads == 0,
       missing.count >= 10 || (!missing.isEmpty && missing.count * 4 >= knownPaths.count),
       !missing.isSubset(of: WebDAVReport.approved) {
      report.heldPaths = missing
    }
    let canCleanUp = report.heldPaths.isEmpty && WebDAVReport.retry == nil && Self.canCleanUp(
      audioCount: audioFiles.count,
      reachedEntryLimit: reachedEntryLimit,
      failedReads: failedReads
    )
    if !canCleanUp {
      os_log(
        "WebDAV cleanup skipped: %d audio files, entry limit reached: %d, failed reads: %d",
        log: log, type: .info, audioFiles.count, reachedEntryLimit ? 1 : 0,
        filesToRead.count - successful.count + plan.attachments.failed
      )
    }
    let itemsToWrite = items
    let embedded = embeddedCovers
    let reread = successful
    report.cleanupSkipped = !canCleanUp
    report.covers += artworkAlbumIDs.count
    // Check the owning task again after waiting for the Core Data queue.
    try Task.checkCancellation()
    let reportRetry = report.partialRetry
    let (updated, removed) = try await storage.async.performAndGet { asyncCompanion -> (WebDAVScanIndex, Int) in
      try Task.checkCancellation()
      var next = plan.previous
      next.complete = canCleanUp
      next.embeddedCovers = embedded
      for file in audioFiles where (!reportRetry && !plan.needsRead.contains(file.relativePath)) || reread.contains(file.relativePath) {
        next.audio[file.relativePath] = .init(file)
      }
      if canCleanUp {
        next.audio = next.audio.filter { activeSongPaths.contains($0.key) }
        next.lyrics = next.lyrics.filter { activeSongPaths.contains($0.key) }
        next.embeddedCovers.formIntersection(activeSongPaths)
        let directories = Set(audioFiles.map(\.directoryPath))
        next.covers = next.covers.filter { directories.contains($0.key) || activeSongPaths.contains($0.key) }
      }
      let account = asyncCompanion.library.getAccount(managedObjectId: accountObjectId)
      if !itemsToWrite.isEmpty {
        FileSourceLibraryWriter.write(
          items: itemsToWrite, account: account, accountInfo: accountInfo,
          library: asyncCompanion.library, cacheFileManager: cacheFileManager
        )
      }
      try plan.attachments.apply(
        previous: plan.previous, next: &next, account: account, library: asyncCompanion.library,
        files: cacheFileManager, reread: reread
      )
      var removed = 0
      if canCleanUp {
        removed = FileSourceLibraryWriter.removeStaleEntries(
          library: asyncCompanion.library,
          account: account,
          activeSongPaths: activeSongPaths,
          cacheFileManager: cacheFileManager
        )
        FileSourceLibraryWriter.deduplicateSongs(
          account: account,
          library: asyncCompanion.library
        )
      }
      FileSourceLibraryWriter.updateDenormalizedValues(
        account: account,
        library: asyncCompanion.library
      )
      try Task.checkCancellation()
      return (next, removed)
    }
    report.removed = removed
    try Task.checkCancellation()
    if let indexURL {
      try await Task.detached(priority: .utility) { try updated.save(to: indexURL) }.value
    }
    try Task.checkCancellation()
    if !plan.attachments.lyrics.isEmpty || !plan.attachments.removedLyrics.isEmpty,
       let playing = FmusicKit.shared.player.currentlyPlaying?.asSong,
       playing.account?.info == accountInfo, let path = playing.url,
       plan.attachments.lyrics[path] != nil || plan.attachments.removedLyrics.contains(path) {
      NotificationCenter.default.post(name: .onlineLyricsDidUpdate, object: nil, userInfo: ["songID": playing.id])
    }
    if !artworkAlbumIDs.isEmpty || !plan.attachments.covers.isEmpty || !plan.attachments.removedCovers.isEmpty {
      ArtworkImageLoader.clearCache()
    }
    report.save(accountInfo)
    if reachedEntryLimit { throw WebDAVError.listingLimit(Self.maximumEntryCount) }
    if failedReads > 0 { throw WebDAVError.incompleteScan(failedReads) }
    if let resumeURL { try? FileManager.default.removeItem(at: resumeURL) }
    storage.settings.accounts.updateSetting(accountInfo) { accountSettings in
      accountSettings.libraryIndexVersion = Self.indexVersion
    }
    Task { @MainActor [accountInfo] in
      await MetadataBackfillService.shared.backfill(accountInfo: accountInfo)
    }
    os_log(
      "WebDAV indexing finished: %d songs in %.1fs",
      log: log,
      type: .info,
      successful.count,
      Date().timeIntervalSince(syncStart)
    )
  }

  // A partial scan may add tracks, but must not remove or merge existing records.
  nonisolated static func canCleanUp(
    audioCount: Int,
    reachedEntryLimit: Bool,
    failedReads: Int
  ) -> Bool {
    audioCount > 0 && !reachedEntryLimit && failedReads == 0
  }

  // MARK: Enumeration

  nonisolated static func enumerate(
    client: WebDAVClient,
    limit: Int,
    discovered: (@MainActor @Sendable ([WebDAVEntry]) async throws -> Void)? = nil
  ) async throws
    -> (entries: [WebDAVEntry], truncated: Bool) {
    var level = [""]
    var visited = Set<String>()
    var entries = [WebDAVEntry]()

    while !level.isEmpty {
      var nextLevel = [String]()
      var index = 0
      while index < level.count {
        try Task.checkCancellation()
        let width = try await PlaybackBandwidth.batchSize(Self.metadataFetchConcurrency)
        let end = min(index + width, level.count)
        let batch = Array(level[index ..< end])
        let responses = try await withThrowingTaskGroup(
          of: [WebDAVEntry].self
        ) { group -> [[WebDAVEntry]] in
          for directory in batch {
            group.addTask {
              try await client.propfind(relativePath: directory, depth: 1)
            }
          }
          var collected = [[WebDAVEntry]]()
          collected.reserveCapacity(batch.count)
          for try await response in group { collected.append(response) }
          return collected
        }
        for response in responses {
          try Task.checkCancellation()
          if let discovered { try await discovered(Array(response.prefix(limit - entries.count))) }
          for entry in response {
            // Only report truncation when another entry actually exists.
            if entries.count == limit { return (entries, true) }
            entries.append(entry)
            if entry.isDirectory, !entry.relativePath.isEmpty,
               visited.insert(entry.relativePath).inserted {
              nextLevel.append(entry.relativePath)
            }
          }
        }
        index = end
      }
      level = nextLevel
    }
    return (entries, false)
  }

  struct Plan: Sendable {
    var previous: WebDAVScanIndex
    var audio = [WebDAVEntry]()
    var needsRead = Set<String>()
    var attachments = WebDAVAttachments()
  }

  nonisolated static func planScan(
    _ audio: [WebDAVEntry], files: [String: WebDAVEntry], existing: [String: WebDAVExistingFileInfo],
    indexURL: URL?, checkpoint: WebDAVScanIndex = WebDAVScanIndex(), client: WebDAVClient, staging: URL, complete: Bool
  ) async throws -> Plan {
    var plan = Plan(previous: .load(from: indexURL))
    for (path, version) in checkpoint.audio where existing[path] != nil {
      plan.previous.complete = false
      plan.previous.audio[path] = version
      plan.previous.lyrics[path] = nil
      plan.previous.covers[(path as NSString).deletingLastPathComponent] = nil
      if checkpoint.embeddedCovers.contains(path) { plan.previous.embeddedCovers.insert(path) }
      else { plan.previous.embeddedCovers.remove(path) }
    }
    var jobs = [WebDAVAttachments.Job]()
    var directories = Set<String>()
    var refreshCovers = Set<String>()
    for file in audio {
      try Task.checkCancellation()
      let path = file.relativePath
      let directory = file.directoryPath
      directories.insert(directory)
      let old = existing[path]
      let unchanged: Bool
      if let old, let version = plan.previous.audio[path] {
        unchanged = version.matches(file) && old.size == file.size
      } else if let old, let date = file.lastModified, file.etag == nil {
        unchanged = old.size == file.size && abs(old.lastModified.timeIntervalSince(date)) < 1
      } else {
        unchanged = false
      }
      if !unchanged || old?.missingArtwork == true {
        plan.audio.append(file)
        plan.needsRead.insert(path)
        refreshCovers.insert(directory)
      }
      let base = (path as NSString).deletingPathExtension
      let pictures = WebDAVScanIndex.imageExtensions.compactMap { files[base + "." + $0] }
      if pictures.isEmpty {
        if complete && plan.previous.covers[path] != nil {
          plan.attachments.removedCovers.insert(path)
          refreshCovers.insert(directory)
        }
      } else if (!unchanged || !plan.previous.embeddedCovers.contains(path)),
                !unchanged || old?.missingArtwork == true || plan.previous.covers[path]?.matches(pictures.first) != true {
        jobs.append(.init(key: path, candidates: pictures, cover: true))
      }
      let candidates = WebDAVScanIndex.lyricPaths(for: file).compactMap { files[$0] }
      let previous = plan.previous.lyrics[path]
      if candidates.isEmpty {
        if complete && previous != nil { plan.attachments.removedLyrics.insert(path) }
      } else if !unchanged || previous?.matches(candidates.first) != true {
        jobs.append(.init(key: path, candidates: candidates, cover: false))
      }
    }
    for directory in directories {
      let candidates = WebDAVScanIndex.coverPaths(in: directory).compactMap { files[$0] }
      let previous = plan.previous.covers[directory]
      if candidates.isEmpty {
        if complete && previous != nil { plan.attachments.removedCovers.insert(directory) }
      } else if refreshCovers.contains(directory) || previous?.matches(candidates.first) != true {
        jobs.append(.init(key: directory, candidates: candidates, cover: true))
      }
    }
    plan.audio.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
    if let retry = WebDAVReport.retry {
      let audioKeys = Set(retry.failures.filter { $0.kind == "audio" }.map(\.key))
      plan.audio = audio.filter { audioKeys.contains($0.relativePath) }
      plan.needsRead = Set(plan.audio.map(\.relativePath))
      plan.attachments = WebDAVAttachments()
      for failure in retry.failures where
        failure.kind == "audio" ? !plan.needsRead.contains(failure.key) : files[failure.path] == nil {
        plan.attachments.failures.append(.init(path: failure.path, reason: "来源中已找不到文件，请完整同步",
                                              key: failure.key, kind: failure.kind))
      }
      jobs = retry.failures.compactMap { failure in
        guard failure.kind != "audio", let entry = files[failure.path] else { return nil }
        return .init(key: failure.key, candidates: [entry], cover: failure.kind == "cover")
      }
    }
    try await plan.attachments.download(jobs, client: client, staging: staging)
    return plan
  }

  // MARK: Metadata

  private nonisolated static func readBatch(
    _ batch: [WebDAVEntry], baseIndex: Int, attachments: WebDAVAttachments?, staging: URL, client: WebDAVClient
  ) async -> [(Int, WebDAVFileItem?, String)] {
    return await withTaskGroup(
      of: (Int, WebDAVFileItem?, String).self
    ) { group -> [(Int, WebDAVFileItem?, String)] in
      for (offset, file) in batch.enumerated() {
        group.addTask {
          do {
            let item = try await Self.read(
              entry: file,
              sidecarURL: attachments?.lyrics[file.relativePath]?.url,
              staging: staging,
              client: client
            )
            return (baseIndex + offset, item, "")
          } catch {
            return (baseIndex + offset, nil, error.localizedDescription)
          }
        }
      }
      var collected = [(Int, WebDAVFileItem?, String)]()
      collected.reserveCapacity(batch.count)
      for await result in group { collected.append(result) }
      return collected.sorted { $0.0 < $1.0 }
    }
  }

  private nonisolated static func read(
    entry: WebDAVEntry,
    sidecarURL: URL?,
    staging: URL,
    client: WebDAVClient
  ) async throws
    -> WebDAVFileItem {
    let extensionName = entry.fileExtension
    let headData = try await client.metadataPrefix(for: entry)
    guard !extensionName.isEmpty, !headData.isEmpty else { throw WebDAVError.invalidResponse }

    let temporaryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension(extensionName)
    defer { try? FileManager.default.removeItem(at: temporaryURL) }
    try headData.write(to: temporaryURL)
    let tags = await AudioTags.read(temporaryURL)
    let duration = tags.duration ?? 0
    let fileName = entry.fileNameWithoutExtension
    let (trackFromName, nameWithoutTrack) = FileSourceMetadataReader.trackNumber(from: fileName)
    let nameParts = nameWithoutTrack.components(separatedBy: " - ")
    let sidecar = sidecarURL.flatMap { try? LyricsSidecarReader.read($0) }
    let lyrics = LyricsTextParser.preferredLocalLyrics(
      sidecar: sidecar,
      embedded: tags.lyrics
    )
    let lyricTags = lyrics.map(LyricMetadataTags.parse)

    let tagTitle = LyricMetadataTags.firstNonEmpty(
      tags.title
    )
    // User libraries name files "Title - Artist"; this fork previously assumed
    // the reverse and swapped every untagged song.
    let title = tagTitle ?? lyricTags?.title
      ?? (nameParts.count >= 2 ? nameParts.first! : nameWithoutTrack)
    let tagArtist = LyricMetadataTags.firstNonEmpty(
      tags.artist
    )
    let artistName = tagArtist ?? lyricTags?.artist
      ?? (nameParts.count >= 2 ? nameParts.dropFirst().joined(separator: " - ") : "Unknown Artist")
    let directoryName = entry.directoryPath.isEmpty
      ? "Unknown Album"
      : (entry.directoryPath as NSString).lastPathComponent
    let albumTag = LyricMetadataTags.firstNonEmpty(
      tags.album
    )
    let albumName = albumTag ?? lyricTags?.album ?? directoryName
    let albumArtist = LyricMetadataTags.firstNonEmpty(
      tags.albumArtist
    )
    let albumKey = FileSourceLibraryWriter.albumKey(
      albumName: albumTag ?? lyricTags?.album,
      artist: artistName, albumArtist: albumArtist, directory: entry.directoryPath
    )
    let mimeType = MimeFileConverter.resolveMimeType(
      remoteContentType: entry.contentType,
      filenameExtension: extensionName
    )
    let bitrate = duration > 0 ? (entry.size * 8) / duration : 0

    // Directory covers are applied separately, once per album.
    let tagArtwork = tags.picture
    var stagedArtwork: URL?
    if let tagArtwork {
      let url = staging.appendingPathComponent(UUID().uuidString)
      try ArtworkImageEncoder.compressedData(from: tagArtwork).write(to: url)
      stagedArtwork = url
    }

    return WebDAVFileItem(
      remotePath: entry.relativePath,
      songID: FileSourceLibraryWriter.stableID(prefix: "webdav_song_", value: entry.relativePath),
      albumID: LibraryHealth.unknown(albumName, artist: false)
        ? FileSourceLibraryWriter.isolatedID("webdav", FileSourceLibraryWriter.stableID(prefix: "webdav_song_", value: entry.relativePath))
        : FileSourceLibraryWriter.albumID(scope: "webdav", key: albumKey),
      title: title,
      artistName: artistName,
      albumArtistName: albumArtist,
      albumName: albumName,
      genreName: tags.genre,
      year: tags.year ?? 0,
      track: tags.track ?? trackFromName,
      duration: duration,
      size: entry.size,
      bitrate: bitrate,
      replayGain: tags.replayGain ?? 0,
      contentType: mimeType,
      stagedArtwork: stagedArtwork,
      lyrics: lyrics,
      addedDate: entry.lastModified ?? Date()
    )
  }
}
