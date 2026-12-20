//
//  LocalLibraryIndexer.swift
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
import UniformTypeIdentifiers

public enum LocalFolderChanges {
  @TaskLocal public static var directories: Set<String>?
}

// MARK: - LocalFileItem

private struct LocalFileItem: Sendable {
  let url: URL
  let relativePath: String
  var songID: String
  let stamp: LocalTrackStamp
  var albumID: String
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
  var artwork: Data? { stagedArtwork.flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) } }
  let lyrics: String?
  let addedDate: Date
}

// MARK: FileSourceMediaItem

extension LocalFileItem: FileSourceMediaItem {
  var playablePath: String { relativePath }
  var localFileURL: URL? { url }
  var idScope: String { "local" }
}

// MARK: - FileSourceMetadata

struct FileSourceMetadata: Sendable {
  let title: String
  let artistName: String
  let albumArtistName: String?
  let albumName: String
  let albumKey: String
  let genreName: String?
  let year: Int
  let track: Int
  let duration: Int
  let size: Int
  let bitrate: Int
  let replayGain: Float
  let contentType: String
  let artwork: Data?
  let lyrics: String?
  let addedDate: Date
}

// MARK: - FileSourceMetadataReader

/// Reads tags and file attributes for folder indexers and single-file import.
enum FileSourceMetadataReader {
  nonisolated static func read(
    fileURL: URL,
    rootURL: URL,
    folderArtwork: Data?
  ) async
    -> FileSourceMetadata? {
    let extensionName = fileURL.pathExtension.lowercased()
    let tags = await AudioTags.read(fileURL)
    let durationSeconds = tags.duration ?? 0

    let values = try? fileURL.resourceValues(
      forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey]
    )
    let size = values?.fileSize ?? 0
    let bitrate = durationSeconds > 0 ? (size * 8) / durationSeconds : 0
    let addedDate = values?.creationDate ?? values?.contentModificationDate ?? Date()

    let lyrics = LyricsTextParser.preferredLocalLyrics(
      sidecar: sidecarLyrics(for: fileURL),
      embedded: tags.lyrics
    )
    let lyricTags = lyrics.map(LyricMetadataTags.parse)

    let fileName = fileURL.deletingPathExtension().lastPathComponent
    let (trackFromName, nameWithoutTrack) = trackNumber(from: fileName)
    let nameParts = nameWithoutTrack.components(separatedBy: " - ")
    let tagTitle = LyricMetadataTags
      .firstNonEmpty(tags.title)
    // User libraries name files "Title - Artist"; this fork previously assumed
    // the reverse and swapped every untagged song.
    let title = tagTitle ?? lyricTags?.title
      ?? (nameParts.count >= 2 ? nameParts.first! : nameWithoutTrack)
    let tagArtist = LyricMetadataTags
      .firstNonEmpty(tags.artist)
    let artistName = tagArtist ?? lyricTags?.artist
      ?? (nameParts.count >= 2 ? nameParts.dropFirst().joined(separator: " - ") : "Unknown Artist")
    let albumFolderURL = fileURL.deletingLastPathComponent()
    let albumTag = LyricMetadataTags
      .firstNonEmpty(tags.album)
    let albumName = albumTag ?? lyricTags?.album
      ?? (
        albumFolderURL.standardizedFileURL.path == rootURL.standardizedFileURL.path
          ? "Unknown Album"
          : albumFolderURL.lastPathComponent
      )
    let albumFolderKey = relativePath(of: albumFolderURL, rootURL: rootURL)
    let albumArtist = LyricMetadataTags.firstNonEmpty(tags.albumArtist)
    let albumKey = FileSourceLibraryWriter.albumKey(
      albumName: albumTag ?? lyricTags?.album,
      artist: artistName, albumArtist: albumArtist, directory: albumFolderKey
    )
    let mimeType = MimeFileConverter.convertToValidMimeTypeWhenNeccessary(
      mimeType: MimeFileConverter.getMIMEType(filenameExtension: extensionName)
        ?? "application/octet-stream"
    )

    // Compress while reading: the items array lives until the whole folder has
    // been read, so multi-megabyte embedded covers would otherwise pile up in memory.
    // Folder covers arrive already compressed from folderArtwork(in:).
    let tagArtwork = tags.picture
    let artwork = tagArtwork.map { ArtworkImageEncoder.compressedData(from: $0) }
      ?? LocalLibraryIndexer.sidecarArtwork(for: fileURL) ?? folderArtwork

    return FileSourceMetadata(
      title: title,
      artistName: artistName,
      albumArtistName: albumArtist,
      albumName: albumName,
      albumKey: albumKey,
      genreName: tags.genre,
      year: tags.year ?? 0,
      track: tags.track ?? trackFromName,
      duration: durationSeconds,
      size: size,
      bitrate: bitrate,
      replayGain: tags.replayGain ?? 0,
      contentType: mimeType,
      artwork: artwork,
      lyrics: lyrics,
      addedDate: addedDate
    )
  }

  nonisolated static func relativePath(of url: URL, rootURL: URL) -> String {
    let rootPath = rootURL.standardizedFileURL.path
    let path = url.standardizedFileURL.path
    if path == rootPath { return "" }
    guard path.hasPrefix(rootPath + "/") else { return "" }
    return String(path.dropFirst(rootPath.count + 1))
  }

  nonisolated static func trackNumber(from fileName: String) -> (Int, String) {
    let trimmed = fileName.trimmingCharacters(in: .whitespaces)
    let digits = trimmed.prefix { $0.isNumber }
    guard !digits.isEmpty, let number = Int(digits) else { return (0, trimmed) }
    var rest = trimmed.dropFirst(digits.count)
    while let first = rest.first, first == "." || first == "-" || first == "_" || first == " " {
      rest = rest.dropFirst()
    }
    return (number, String(rest))
  }

  nonisolated static func sidecarLyrics(for fileURL: URL) -> String? {
    for pathExtension in WebDAVScanIndex.lyricExtensions {
      let lyricsURL = fileURL.deletingPathExtension().appendingPathExtension(pathExtension)
      if let data = try? Data(contentsOf: lyricsURL, options: .mappedIfSafe),
         let content = LyricsSidecarReader.text(from: data),
         !content.isEmpty {
        return content
      }
    }
    return nil
  }
}

// MARK: - LocalLibraryIndexer

@MainActor
final class LocalLibraryIndexer: LibrarySyncer {
  nonisolated static let audioExtensions: Set<String> = [
    "flac", "mp3", "m4a", "mp4", "aac", "wav", "aiff", "aif", "ogg", "oga", "opus",
  ]
  nonisolated private static let coverFileNames = WebDAVScanIndex.coverPaths(in: "")

  private let accountObjectId: NSManagedObjectID
  private let accountInfo: AccountInfo
  private let storage: PersistentStorage
  private let credentials: LoginCredentials?
  private let log = OSLog(subsystem: "fmusic", category: "LocalLibraryIndexer")

  init(account: Account, storage: PersistentStorage, credentials: LoginCredentials?) {
    self.accountObjectId = account.managedObject.objectID
    self.accountInfo = account.info
    self.storage = storage
    self.credentials = credentials
  }

  // MARK: LibrarySyncer

  func requestSimilarSongs(song: Song, count: Int) async throws -> [Song] {
    let account = storage.main.library.getAccount(info: accountInfo)
    return storage.main.library.getSimilarSongs(for: account, to: song, count: count)
  }

  private static var activeIndexTasks = [AccountInfo: Task<(), Error>]()

  static func cancelIndexing(for info: AccountInfo) {
    activeIndexTasks[info]?.cancel()
  }

  func syncInitial(statusNotifyier: SyncCallbacks?) async throws {
    if let existingTask = Self.activeIndexTasks[accountInfo] {
      try await existingTask.value
      return
    }
    let accountInfo = accountInfo
    let indexTask = Task { [weak self] in
      guard let self else { return }
      try await performIndexing(statusNotifyier: statusNotifyier)
    }
    Self.activeIndexTasks[accountInfo] = indexTask
    defer { Self.activeIndexTasks.removeValue(forKey: accountInfo) }
    try await indexTask.value
  }

  private func performIndexing(statusNotifyier: SyncCallbacks?) async throws {
    guard let credentials else { throw LocalFolderError.noFolderSelected }
    let folderURL = try LocalFolderAccess.shared.activate(credentials: credentials)
    let accountObjectId = accountObjectId
    let accountInfo = accountInfo
    let cacheFileManager = CacheFileManager.shared
    let initial = (statusNotifyier as? LibrarySyncProgressBridge)?.batchSaved != nil
    let resumeURL = cacheFileManager.getOrCreateAbsoluteAccountDirectory(for: accountInfo)?
      .appendingPathComponent("import-local-v1.plist")
    var checkpoint = initial ? await Task.detached { WebDAVScanIndex.load(from: resumeURL) }.value : WebDAVScanIndex()
    let indexURL = resumeURL?.deletingLastPathComponent().appendingPathComponent("local-tracks-v1.plist")
    let known = try await storage.async.performAndGet { companion in
      let account = companion.library.getAccount(managedObjectId: accountObjectId)
      var result = [String: String]()
      for song in companion.library.getSongs(for: account) where song.id.hasPrefix("local_song_") {
        if let path = song.url { result[path] = song.id }
      }
      return result
    }
    var index = await Task.detached { LocalTrackIndex(known: known, saved: LocalTrackIndex.load(indexURL)) }.value
    var protectedPaths = Set<String>()
    let rootKeys: Set<URLResourceKey> = [.volumeIdentifierKey, .fileResourceIdentifierKey]
    let root = try folderURL.resourceValues(forKeys: rootKeys)
    var batches = InitialImportBatches()
    var items = [LocalFileItem]()
    let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: staging) }
    var lastFolder: URL?
    var folderArtwork: Data?
    var paths = Set<String>()
    var failed = 0
    statusNotifyier?.notifySyncStarted(ofType: .song, totalCount: 0)
    for try await chunk in Self.audioFiles(in: folderURL) {
      for (fileURL, entry) in chunk {
        try Task.checkCancellation()
        let path = entry.relativePath
        paths.insert(path)
        defer { statusNotifyier?.notifyParsedObject(ofType: .song) }
        if let directories = LocalFolderChanges.directories, !initial, index.hasRecord(path),
           !directories.contains(fileURL.deletingLastPathComponent().standardizedFileURL.path) {
          protectedPaths.insert(path)
          continue
        }
        if known[path] != nil, checkpoint.audio[path]?.matches(entry) == true { protectedPaths.insert(path); continue }
        let folder = fileURL.deletingLastPathComponent()
        if lastFolder != folder {
          lastFolder = folder
          folderArtwork = await Task.detached(priority: .utility) { Self.folderArtwork(in: folder) }.value
        }
        guard var item = try await Self.read(fileURL: fileURL, rootURL: folderURL, folderArtwork: folderArtwork,
                                             staging: staging)
        else { failed += 1; protectedPaths.insert(path); continue }
        item.songID = index.resolve(path: path, stamp: item.stamp, root: folderURL)
        if LibraryHealth.unknown(item.albumName, artist: false) {
          item.albumID = FileSourceLibraryWriter.isolatedID("local", item.songID)
        }
        items.append(item)
        if initial {
          checkpoint.audio[path] = .init(entry)
          let before = batches.saved
          try await batches.flush(items, hasMore: true, callbacks: statusNotifyier,
                                  storage: storage, id: accountObjectId, info: accountInfo)
          if batches.saved > before {
            items.removeAll()
            let snapshot = index
            try await Task.detached { try snapshot.save(to: indexURL, retainingPrevious: true) }.value
            try await checkpoint.persist(at: resumeURL)
          }
        }
      }
    }
    try Task.checkCancellation()
    let itemsToWrite = items
    let activeSongPaths = paths
    // A disconnected volume or incomplete traversal cannot authorize removals.
    let current = try URL(fileURLWithPath: folderURL.path).resourceValues(forKeys: rootKeys)
    guard FileManager.default.isReadableFile(atPath: folderURL.path),
          current.volumeIdentifier?.isEqual(root.volumeIdentifier) == true,
          current.fileResourceIdentifier?.isEqual(root.fileResourceIdentifier) == true
    else { throw LocalFolderError.accessDenied }
    let snapshot = index
    let protected = protectedPaths
    let canPrune = paths.count > failed && !paths.isEmpty
    try await storage.async.perform { asyncCompanion in
      let account = asyncCompanion.library.getAccount(managedObjectId: accountObjectId)
      try Task.checkCancellation()
      FileSourceLibraryWriter.write(
        items: itemsToWrite,
        account: account,
        accountInfo: accountInfo,
        library: asyncCompanion.library,
        cacheFileManager: cacheFileManager
      )
      if canPrune {
        FileSourceLibraryWriter.removeStaleEntries(
          library: asyncCompanion.library,
          account: account,
          activeSongPaths: activeSongPaths,
          localIDs: snapshot.records.mapValues { $0.id }, protectedPaths: protected,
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
    }
    try await Task.detached { try snapshot.save(to: indexURL, retainingPrevious: !canPrune || !protected.isEmpty) }.value
    if let resumeURL { try? FileManager.default.removeItem(at: resumeURL) }
    os_log("Local indexing finished: %d songs", log: log, type: .info, paths.count - failed)
    Task { @MainActor [accountInfo] in
      await MetadataBackfillService.shared.backfill(accountInfo: accountInfo)
    }
  }

  // MARK: Helpers

  // Enumerate off the main actor. A failed subtree must never authorize stale-file removal.
  nonisolated static func audioFiles(in folderURL: URL) -> AsyncThrowingStream<[(URL, WebDAVEntry)], Error> {
    AsyncThrowingStream { stream in
      let worker = Task.detached(priority: .utility) {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(
          at: folderURL, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants],
          errorHandler: { _, error in stream.finish(throwing: error); return false }
        ) else { stream.finish(throwing: CocoaError(.fileReadNoSuchFile)); return }
        var chunk = [(URL, WebDAVEntry)]()
        var first = true
        do {
          while let url = enumerator.nextObject() as? URL {
            try Task.checkCancellation()
            guard audioExtensions.contains(url.pathExtension.lowercased()) else { continue }
            let values = try url.resourceValues(forKeys: keys)
            guard values.isRegularFile == true else { continue }
            let path = FileSourceMetadataReader.relativePath(of: url, rootURL: folderURL)
            chunk.append((url, WebDAVEntry(relativePath: path, isDirectory: false, size: values.fileSize ?? 0,
                                            lastModified: values.contentModificationDate, contentType: nil)))
            if chunk.count >= (first ? 6 : 128) {
              stream.yield(chunk)
              chunk.removeAll()
              first = false
            }
          }
          if !chunk.isEmpty { stream.yield(chunk) }
          stream.finish()
        } catch { stream.finish(throwing: error) }
      }
      stream.onTermination = { _ in worker.cancel() }
    }
  }

  nonisolated private static func read(
    fileURL: URL,
    rootURL: URL,
    folderArtwork: Data?, staging: URL
  ) async throws
    -> LocalFileItem? {
    let songRelativePath = FileSourceMetadataReader.relativePath(of: fileURL, rootURL: rootURL)
    guard !songRelativePath.isEmpty,
          let metadata = await FileSourceMetadataReader.read(
            fileURL: fileURL,
            rootURL: rootURL,
            folderArtwork: folderArtwork
          )
    else { return nil }

    guard metadata.size > 0, metadata.duration > 0 || ["ogg", "oga", "opus"].contains(fileURL.pathExtension.lowercased()),
          let stamp = try? LocalTrackStamp.read(fileURL, duration: metadata.duration) else { return nil }
    let albumID = FileSourceLibraryWriter.albumID(scope: "local", key: metadata.albumKey)
    var staged: URL?
    if let artwork = metadata.artwork {
      let destination = staging.appendingPathComponent(UUID().uuidString)
      try artwork.write(to: destination)
      staged = destination
    }
    return LocalFileItem(
      url: fileURL,
      relativePath: songRelativePath,
      songID: "", // Assigned by the account index before writing.
      stamp: stamp,
      albumID: albumID,
      title: metadata.title,
      artistName: metadata.artistName,
      albumArtistName: metadata.albumArtistName,
      albumName: metadata.albumName,
      genreName: metadata.genreName,
      year: metadata.year,
      track: metadata.track,
      duration: metadata.duration,
      size: metadata.size,
      bitrate: metadata.bitrate,
      replayGain: metadata.replayGain,
      contentType: metadata.contentType,
      stagedArtwork: staged,
      lyrics: metadata.lyrics,
      addedDate: metadata.addedDate
    )
  }

  nonisolated static func folderArtwork(in folderURL: URL) -> Data? {
    readArtwork(coverFileNames.map { folderURL.appendingPathComponent($0) })
  }

  nonisolated static func sidecarArtwork(for audio: URL) -> Data? {
    readArtwork(WebDAVScanIndex.imageExtensions.map {
      audio.deletingPathExtension().appendingPathExtension($0)
    })
  }

  nonisolated private static func readArtwork(_ candidates: [URL]) -> Data? {
    for coverURL in candidates {
      if let data = try? Data(contentsOf: coverURL, options: .mappedIfSafe), data.count <= 24 * 1024 * 1024, ArtworkImageEncoder.isDecodable(data) {
        // One compressed copy per folder; every song in it shares this data.
        return ArtworkImageEncoder.compressedData(from: data)
      }
    }
    return nil
  }
}
