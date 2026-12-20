//
//  CacheFileManager.swift
//  fmusicKit
//
//  Created by Maximilian Bauer on 24.04.24.
//  Copyright (c) 2019 Maximilian Bauer. All rights reserved.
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
import UniformTypeIdentifiers

// MARK: - MimeFileConverter

public class MimeFileConverter {
  static let filenameExtensionUnknown = "unknown"
  static let mimeTypeUnknown = "application/octet-stream"

  static let mimeTypes = [
    "ogg": "audio/ogg",
    "oga": "audio/ogg",
    "ogx": "application/ogg",
    "opus": "audio/opus",
    "flac": "audio/x-flac", // the case "audio/flac" is already covered by UTType
  ]

  static let iOSIncompatibleMimeTypes = [
    "audio/x-ms-wma",
    mimeTypeUnknown,
  ]

  static let conversionNeededMimeTypes = [
    "audio/x-flac": "audio/flac",
    "audio/m4a": "audio/mp4",
    // m4b is MP4 audio. The player can't open an m4b whose index comes after the audio
    // unless the file is named .mp4 or the server sends audio/mp4.
    "audio/m4b": "audio/mp4",
    "audio/x-m4b": "audio/mp4",
  ]

  static func convertToValidMimeTypeWhenNeccessary(mimeType: String) -> String {
    let mimeTypeLowerCased = mimeType.lowercased()
    return Self.conversionNeededMimeTypes[mimeTypeLowerCased] ?? mimeTypeLowerCased
  }

  /// Resolves a usable audio MIME type, ignoring generic binary fallbacks such as
  /// `application/octet-stream` (frequently returned by WebDAV servers) in favor of
  /// inferring the type from the file extension.
  static func resolveMimeType(
    remoteContentType: String?,
    filenameExtension: String?
  ) -> String {
    let normalizedRemote = remoteContentType?
      .split(separator: ";").first
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    let usableRemote = normalizedRemote.flatMap { type -> String? in
      guard !type.isEmpty,
            type != mimeTypeUnknown,
            type != "binary/octet-stream"
      else { return nil }
      return type
    }
    let resolved = usableRemote
      ?? getMIMEType(filenameExtension: filenameExtension)
      ?? mimeTypeUnknown
    return convertToValidMimeTypeWhenNeccessary(mimeType: resolved)
  }

  static func isMimeTypePlayableOniOS(mimeType: String) -> Bool {
    !iOSIncompatibleMimeTypes.contains(where: { $0 == mimeType.lowercased() })
  }

  static func getMIMEType(filenameExtension: String?) -> String? {
    guard let filenameExtension = filenameExtension?.lowercased(),
          filenameExtension != "raw"
    else { return nil }

    let mimeType = UTType(filenameExtension: filenameExtension)?.preferredMIMEType ??
      mimeTypes[filenameExtension] ??
      Self.mimeTypeUnknown
    return mimeType
  }

  static func getFilenameExtension(mimeType: String?) -> String {
    guard let mimeType = mimeType.map(convertToValidMimeTypeWhenNeccessary)
    else { return Self.filenameExtensionUnknown }

    let fileExt = UTType(mimeType: mimeType)?.preferredFilenameExtension ??
      mimeTypes.findKey(forValue: mimeType) ??
      Self.filenameExtensionUnknown
    return fileExt
  }
}

// MARK: - CacheFileManager

final public class CacheFileManager: Sendable {
  public static let shared = CacheFileManager()
  /// Explicit opt-in used by the storage settings switch. Defaults to off so the
  /// app never deletes downloaded files without the user asking for it.
  public static let automaticEvictionDefaultsKey = "fmusic.cacheAutomaticEvictionEnabled"

  // Get the URL to the app container's 'Library' directory.
  private let fmusicLibraryDirectory: URL?
  private let sizeLock = NSLock()
  private nonisolated(unsafe) var sizes = [AccountInfo: Int64]()
  private let playbackLock = NSLock()
  private nonisolated(unsafe) var playingPaths = Set<String>()
  private let cleanupLock = NSLock()

  // Size reads stay independent of disk IO. Serialize each account's file mutations
  // with its size scans, including nested replacement/removal and post-delete recounts.
  private nonisolated(unsafe) var fileLocks = [AccountInfo: NSRecursiveLock]()

  private func fileLock(for account: AccountInfo) -> NSRecursiveLock {
    sizeLock.withLock {
      if let existing = fileLocks[account] { return existing }
      let lock = NSRecursiveLock()
      fileLocks[account] = lock
      return lock
    }
  }

  public var completePlayableCacheSize: Int64 {
    sizeLock.withLock { sizes.values.reduce(0, +) }
  }

  public func getPlayableCacheSize(for accountInfo: AccountInfo) -> Int64 {
    sizeLock.withLock { sizes[accountInfo] ?? 0 }
  }

  func protectPlayback(_ paths: [URL]) {
    let absolute = paths.compactMap { getAbsolutefmusicPath(relFilePath: $0)?.standardizedFileURL.path }
    playbackLock.withLock { playingPaths = Set(absolute) }
  }

  /// Use an isolated cache root without starting a background account scan.
  init(libraryDirectory: URL) {
    fmusicLibraryDirectory = libraryDirectory
  }

  init() {
    // the action to get fmusic's library directory takes long -> save it in cache
    if let bundleIdentifier = Bundle.main.bundleIdentifier,
       // Get the URL to the app container's 'Library' directory.
       var url = try? FileManager.default.url(
         for: .libraryDirectory,
         in: .userDomainMask,
         appropriateFor: nil,
         create: true
       ) {
      // Append the bundle identifier to the retrieved URL.
      url.appendPathComponent(bundleIdentifier, isDirectory: true)
      if let active = UserDefaults.standard.url(forKey: Self.activeLocationKey) {
        self.fmusicLibraryDirectory = FileManager.default.fileExists(atPath: active.path) ? active : nil
      } else {
        self.fmusicLibraryDirectory = url
      }
    } else {
      self.fmusicLibraryDirectory = nil
    }

    checkfmusicDirectory()
    Task.detached(priority: .utility) { [weak self] in
      self?.recalculatePlayableCacheSizes()
    }
  }

  public func recalculatePlayableCacheSizes() {
    for account in getAccounts() { refreshSize(for: account) }
  }

  @discardableResult
  func refreshSize(for account: AccountInfo) -> Int64 {
    let lock = fileLock(for: account)
    lock.lock()
    defer { lock.unlock() }
    let bytes = cacheUsage(for: account).total
    sizeLock.withLock { sizes[account] = bytes }
    return bytes
  }

  func checkfmusicDirectory() {
    guard let fmusicLibraryDirectory else { return }
    if createDirectoryIfNeeded(at: fmusicLibraryDirectory) {
      try? markItemAsExcludedFromBackup(at: fmusicLibraryDirectory)
    }
  }

  nonisolated public func moveItemToTempDirectoryWithUniqueName(at: URL) throws -> URL {
    // Get the URL to the app container's 'tmp' directory.
    var tmpFileURL = FileManager.default.temporaryDirectory
    tmpFileURL.appendPathComponent(UUID().uuidString, isDirectory: false)
    try FileManager.default.moveItem(at: at, to: tmpFileURL)
    return tmpFileURL
  }

  public func moveExcludedFromBackupItem(at: URL, to: URL, accountInfo: AccountInfo) throws {
    let lock = fileLock(for: accountInfo)
    lock.lock()
    defer { lock.unlock() }
    guard accepts(to, for: accountInfo, allowLink: false), !Self.isLink(at),
          at.standardizedFileURL != to.standardizedFileURL else { throw CocoaError(.fileWriteNoPermission) }
    if let root = fmusicLibraryDirectory,
       isFileURLInsideDirectory(fileURL: at, directoryURL: root.appendingPathComponent("accounts")),
       !accepts(at, for: accountInfo, allowLink: false) { throw CocoaError(.fileWriteNoPermission) }
    let subDir = to.deletingLastPathComponent()
    if createDirectoryIfNeeded(at: subDir) {
      try? markItemAsExcludedFromBackup(at: subDir)
    }
    let old = accountFileSize(at: to, accountInfo: accountInfo) ?? 0
    // Stage on the destination volume before replacing a valid copy.
    let staging = subDir.appendingPathComponent(".incoming-" + UUID().uuidString)
    try FileManager.default.moveItem(at: at, to: staging)
    defer { try? FileManager.default.removeItem(at: staging) }
    try markItemAsExcludedFromBackup(at: staging)
    if FileManager.default.fileExists(atPath: to.path) {
      _ = try FileManager.default.replaceItemAt(to, withItemAt: staging, options: .usingNewMetadataOnly)
    } else {
      try FileManager.default.moveItem(at: staging, to: to)
    }
    let new = accountFileSize(at: to, accountInfo: accountInfo) ?? 0
    if new != old { adjustSize(by: new - old, for: accountInfo) }
  }

  public func move(from: URL?, to: URL?) throws {
    guard let from, let to else { return }
    if createDirectoryIfNeeded(at: to) {
      try? markItemAsExcludedFromBackup(at: to)
    }
    let items = contentsOfDirectory(url: from)
    for file in items {
      let destinationFileURL = to.appendingPathComponent(file.lastPathComponent)
      try FileManager.default.moveItem(at: file, to: destinationFileURL)
    }
    try markItemAsExcludedFromBackup(at: to)
  }

  @discardableResult
  public func createDirectoryIfNeeded(at url: URL) -> Bool {
    guard !FileManager.default.fileExists(atPath: url.path) else { return false }
    return (try? FileManager.default.createDirectory(
      at: url,
      withIntermediateDirectories: true,
      attributes: [:]
    )) != nil
  }

  private func adjustSize(by delta: Int64, for account: AccountInfo) {
    sizeLock.withLock { sizes[account] = max(0, (sizes[account] ?? 0) + delta) }
  }

  private func isFileURLInsideDirectory(fileURL: URL, directoryURL: URL) -> Bool {
    let directory = directoryURL.standardizedFileURL.path
    return fileURL.standardizedFileURL.path.hasPrefix(directory.hasSuffix("/") ? directory : directory + "/")
  }

  public func removeItem(at itemUrl: URL, accountInfo: AccountInfo) throws {
    let lock = fileLock(for: accountInfo)
    lock.lock()
    defer { lock.unlock() }
    guard accepts(itemUrl, for: accountInfo, allowLink: true) else { throw CocoaError(.fileWriteNoPermission) }
    let size = accountFileSize(at: itemUrl, accountInfo: accountInfo)
    try FileManager.default.removeItem(at: itemUrl)
    if let size {
      adjustSize(by: -size, for: accountInfo)
    }
  }

  func removeIfUnchanged(_ file: URL, ticket: CacheRemoval, for owner: AccountInfo) throws {
    let lock = fileLock(for: owner)
    lock.lock()
    defer { lock.unlock() }
    guard accepts(file, for: owner, allowLink: true),
          ticket == CacheRemoval(file: file, relative: ticket.relative) else { return }
    try removeItem(at: file, accountInfo: owner)
  }

  private func accountFileSize(at url: URL, accountInfo: AccountInfo) -> Int64? {
    guard url.deletingLastPathComponent().lastPathComponent != "offline",
          let root = getOrCreateAbsoluteAccountDirectory(for: accountInfo),
          isFileURLInsideDirectory(fileURL: url, directoryURL: root)
    else { return nil }
    // URL resource values can retain the previous size across an atomic replacement.
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    guard attributes?[.type] as? FileAttributeType == .typeRegular else { return nil }
    return (attributes?[.size] as? NSNumber)?.int64Value
  }

  private func getOrCreateSubDirectory(subDirectoryNames: [String]) -> URL? {
    var url: URL? = fmusicLibraryDirectory
    for subDirName in subDirectoryNames {
      guard Self.validComponent(subDirName) else { return nil }
      url = url?.appendingPathComponent(
        subDirName,
        isDirectory: true
      )
      guard let url, !Self.isLink(url) else { return nil }
      if createDirectoryIfNeeded(at: url) {
        try? markItemAsExcludedFromBackup(at: url)
      }
    }
    return url
  }

  public func deleteAccountCache(accountInfo: AccountInfo) {
    let lock = fileLock(for: accountInfo)
    lock.lock()
    defer { lock.unlock() }
    if let absAccountDir = getOrCreateAbsoluteAccountDirectory(for: accountInfo) {
      if (try? FileManager.default.removeItem(at: absAccountDir)) != nil {
        sizeLock.withLock { sizes[accountInfo] = nil }
      }
    }
  }

  public func deletePlayableCache(accountInfo: AccountInfo) {
    let lock = fileLock(for: accountInfo)
    lock.lock()
    defer { lock.unlock() }
    if let absSongsDir = getOrCreateAbsoluteSongsDirectory(for: accountInfo) {
      try? FileManager.default.removeItem(at: absSongsDir)
    }
    if let absEpisodesDir = getOrCreateAbsolutePodcastEpisodesDirectory(for: accountInfo) {
      try? FileManager.default.removeItem(at: absEpisodesDir)
    }
    if let absEmbeddedArtworksDir = getOrCreateAbsoluteEmbeddedArtworksDirectory(for: accountInfo) {
      try? FileManager.default.removeItem(at: absEmbeddedArtworksDir)
    }
    refreshSize(for: accountInfo)
  }

  public func deleteRemoteArtworkCache(accountInfo: AccountInfo) {
    let lock = fileLock(for: accountInfo)
    lock.lock()
    defer { lock.unlock() }
    if let absArtworksDir = getOrCreateAbsoluteArtworksDirectory(for: accountInfo) {
      try? FileManager.default.removeItem(at: absArtworksDir)
      refreshSize(for: accountInfo)
    }
  }

  /// Cache footprint of every directory that belongs to an account. Audio and the
  /// auxiliary artwork/lyrics caches all count toward the user's cache limit.
  public struct CacheUsage: Sendable {
    public let songs: Int64
    public let episodes: Int64
    public let artworks: Int64
    public let embeddedArtworks: Int64
    public let lyrics: Int64

    public var total: Int64 { songs + episodes + artworks + embeddedArtworks + lyrics }
  }

  public struct CacheEvictionPlan: Sendable {
    public let files: [URL]
    public let totalBytes: Int64
    public let bytesOverLimit: Int64
    public var isEmpty: Bool { files.isEmpty }
  }

  public func cacheUsage(for accountInfo: AccountInfo) -> CacheUsage {
    CacheUsage(
      songs: getOrCreateAbsoluteSongsDirectory(for: accountInfo)
        .map(directorySize) ?? 0,
      episodes: getOrCreateAbsolutePodcastEpisodesDirectory(for: accountInfo)
        .map(directorySize) ?? 0,
      artworks: getOrCreateAbsoluteArtworksDirectory(for: accountInfo)
        .map(directorySize) ?? 0,
      embeddedArtworks: getOrCreateAbsoluteEmbeddedArtworksDirectory(for: accountInfo)
        .map(directorySize) ?? 0,
      lyrics: getOrCreateAbsoluteLyricsDirectory(for: accountInfo)
        .map(directorySize) ?? 0
    )
  }

  /// Builds a dry-run LRU eviction plan. Files touched in the last 15 minutes are
  /// protected so the currently playing item and freshly downloaded files are not
  /// removed. Nothing is deleted by this method.
  public func makeCacheEvictionPlan(
    for accountInfo: AccountInfo,
    limitBytes: Int64,
    protectedPaths: Set<String> = [],
    now: Date = Date()
  )
    -> CacheEvictionPlan {
    let usage = cacheUsage(for: accountInfo)
    let protectedPaths = playbackLock.withLock { playingPaths.union(protectedPaths) }
    guard limitBytes > 0, usage.total > limitBytes else {
      return CacheEvictionPlan(files: [], totalBytes: 0, bytesOverLimit: 0)
    }
    let directories = [
      getOrCreateAbsoluteSongsDirectory(for: accountInfo),
      getOrCreateAbsolutePodcastEpisodesDirectory(for: accountInfo),
      getOrCreateAbsoluteArtworksDirectory(for: accountInfo),
      getOrCreateAbsoluteEmbeddedArtworksDirectory(for: accountInfo),
      getOrCreateAbsoluteLyricsDirectory(for: accountInfo),
    ].compactMap { $0 }

    let recentCutoff = now.addingTimeInterval(-15 * 60)
    var candidates = [(url: URL, date: Date, size: Int64)]()
    for directory in directories {
      candidates.append(contentsOf: evictionCandidates(in: directory))
    }
    let manualDirectory = getOrCreateAbsoluteLyricsDirectory(for: accountInfo)?
      .appendingPathComponent("manual").standardizedFileURL.path
    candidates = candidates.filter { candidate in
      let path = candidate.url.standardizedFileURL.path
      if let manualDirectory, path.hasPrefix(manualDirectory + "/") { return false }
      return !protectedPaths.contains(path) && candidate.date < recentCutoff
    }.sorted { $0.date < $1.date }

    let bytesOverLimit = usage.total - limitBytes
    var selected = [URL]()
    var freed: Int64 = 0
    for candidate in candidates where freed < bytesOverLimit {
      selected.append(candidate.url)
      freed += candidate.size
    }
    return CacheEvictionPlan(
      files: selected,
      totalBytes: freed,
      bytesOverLimit: bytesOverLimit
    )
  }

  /// Serialize the plan and its application. The player can change tracks during a scan.
  func cleanCache(
    for account: AccountInfo, limitBytes: Int64, clearAudio: Bool,
    library: LibraryStorage, now: Date = Date(), onFailure: (Error) -> Void = { _ in }
  ) throws -> Int {
    try cleanupLock.withLock {
      guard let owner = library.getAccount(ident: account.ident),
            let root = fmusicLibraryDirectory else { return 0 }
      let pending = try library.pendingDownloadPaths(for: owner)
      let files: [URL]
      if clearAudio {
        files = [getOrCreateAbsoluteSongsDirectory(for: account),
                 getOrCreateAbsolutePodcastEpisodesDirectory(for: account),
                 getOrCreateAbsoluteEmbeddedArtworksDirectory(for: account)]
          .compactMap { $0 }.flatMap { evictionCandidates(in: $0).map(\.url) }
      } else {
        let pendingPaths = Set(pending.map { root.appendingPathComponent($0).standardizedFileURL.path })
        files = makeCacheEvictionPlan(
          for: account, limitBytes: limitBytes, protectedPaths: pendingPaths, now: now
        ).files
      }
      defer { refreshSize(for: account) }
      var candidates = [(URL, CacheRemoval)]()
      let prefix = root.standardizedFileURL.path + "/"
      let cutoff = now.addingTimeInterval(-900)
      let lock = fileLock(for: account)
      for file in files {
        let path = file.standardizedFileURL.path
        guard path.hasPrefix(prefix), !pending.contains(String(path.dropFirst(prefix.count))) else { continue }
        lock.lock()
        defer { lock.unlock() }
        guard accepts(file, for: account, allowLink: false),
              !playbackLock.withLock({ playingPaths.contains(path) }),
              let values = try? file.resourceValues(forKeys: [.contentAccessDateKey, .contentModificationDateKey]),
              clearAudio || max(values.contentAccessDate ?? .distantPast,
                                values.contentModificationDate ?? .distantPast) < cutoff,
              let ticket = CacheRemoval(file: file, relative: String(path.dropFirst(prefix.count)))
        else { continue }
        candidates.append((file, ticket))
      }
      guard !candidates.isEmpty else { return 0 }
      // Cache maintenance runs in a dedicated context. Commit once before
      // touching disk. An orphan left by an I/O failure is eligible next run.
      let removed = Set(candidates.map { $0.1.relative })
      try library.clearRemovedCachePaths(removed, for: owner)
      try library.commitCacheChanges()
      var count = 0
      for (file, ticket) in candidates {
        lock.lock()
        defer { lock.unlock() }
        playbackLock.withLock {
          guard !playingPaths.contains(file.standardizedFileURL.path),
                accepts(file, for: account, allowLink: false),
                ticket == CacheRemoval(file: file, relative: ticket.relative) else { return }
          do { try FileManager.default.removeItem(at: file); count += 1 }
          catch { onFailure(error) }
        }
      }
      return count
    }
  }

  private func evictionCandidates(in directory: URL)
    -> [(url: URL, date: Date, size: Int64)] {
    guard let enumerator = FileManager.default.enumerator(
      at: directory,
      includingPropertiesForKeys: [
        .isRegularFileKey, .isSymbolicLinkKey,
        .fileSizeKey,
        .contentModificationDateKey,
        .contentAccessDateKey,
      ]
    )
    else { return [] }

    var result = [(url: URL, date: Date, size: Int64)]()
    for case let url as URL in enumerator {
      guard let values = try? url.resourceValues(forKeys: [
        .isRegularFileKey, .isSymbolicLinkKey,
        .fileSizeKey,
        .contentModificationDateKey,
        .contentAccessDateKey,
      ]),
        values.isRegularFile == true, values.isSymbolicLink != true,
        let size = values.fileSize,
        size > 0
      else { continue }
      let date = max(values.contentAccessDate ?? .distantPast, values.contentModificationDate ?? .distantPast)
      result.append((url, date, Int64(size)))
    }
    return result
  }

  /// Size of this account's downloaded artwork on disk. Unlike `getPlayableCacheSize`, this is
  /// not backed by a maintained running total -- it walks the artwork directory on every call --
  /// so callers should compute it on demand rather than on a high-frequency timer.
  public func getArtworkCacheSize(for accountInfo: AccountInfo) -> Int64 {
    guard let absArtworksDir = getOrCreateAbsoluteArtworksDirectory(for: accountInfo)
    else { return 0 }
    return directorySize(url: absArtworksDir)
  }

  private static let artworkFileExtension = "png"
  private static let lyricsFileExtension = "xml"
  private static let accountsDir = URL(string: "accounts")!
  private static let songsDir = URL(string: "songs")!
  private static let episodesDir = URL(string: "episodes")!
  private static let artworksDir = URL(string: "artworks")!
  private static let embeddedArtworksDir = URL(string: "embedded-artworks")!
  private static let lyricsDir = URL(string: "lyrics")!

  public func getOrCreateAbsoluteServerDirectory() -> URL? {
    getOrCreateSubDirectory(subDirectoryNames: [Self.accountsDir.path])
  }

  public func getOrCreateAbsoluteUserDirectory(server: String) -> URL? {
    getOrCreateSubDirectory(subDirectoryNames: [Self.accountsDir.path, server])
  }

  private func getRelAccountPaths(for account: AccountInfo, dirName: String?) -> [String] {
    if let dirName {
      return [Self.accountsDir.path, account.serverHash, account.userHash, dirName]
    } else {
      return [Self.accountsDir.path, account.serverHash, account.userHash]
    }
  }

  public func getOrCreateAbsoluteAccountDirectory(for account: AccountInfo) -> URL? {
    getOrCreateSubDirectory(subDirectoryNames: getRelAccountPaths(
      for: account,
      dirName: nil
    ))
  }

  public func getRelPath(for account: AccountInfo) -> URL? {
    guard Self.validComponent(account.serverHash), Self.validComponent(account.userHash) else { return nil }
    return Self.accountsDir.appendingPathComponent(account.serverHash)
      .appendingPathComponent(account.userHash)
  }

  public func getOrCreateAbsoluteSongsDirectory(for account: AccountInfo) -> URL? {
    getOrCreateSubDirectory(subDirectoryNames: getRelAccountPaths(
      for: account,
      dirName: Self.songsDir.path
    ))
  }

  public func getRelSongsDirectory(for account: AccountInfo) -> URL? {
    getRelPath(for: account)?.appendingPathComponent(Self.songsDir.path)
  }

  public func getOrCreateAbsolutePodcastEpisodesDirectory(for account: AccountInfo) -> URL? {
    getOrCreateSubDirectory(subDirectoryNames: getRelAccountPaths(
      for: account,
      dirName: Self.episodesDir.path
    ))
  }

  public func getRelPodcastEpisodesDirectory(for account: AccountInfo) -> URL? {
    getRelPath(for: account)?.appendingPathComponent(Self.episodesDir.path)
  }

  public func getOrCreateAbsoluteArtworksDirectory(for account: AccountInfo) -> URL? {
    getOrCreateSubDirectory(subDirectoryNames: getRelAccountPaths(
      for: account,
      dirName: Self.artworksDir.path
    ))
  }

  public func getRelArtworkDirectory(for account: AccountInfo) -> URL? {
    getRelPath(for: account)?.appendingPathComponent(Self.artworksDir.path)
  }

  public func getOrCreateAbsoluteEmbeddedArtworksDirectory(for account: AccountInfo) -> URL? {
    getOrCreateSubDirectory(subDirectoryNames: getRelAccountPaths(
      for: account,
      dirName: Self.embeddedArtworksDir.path
    ))
  }

  public func getRelEmbeddedArtworkDirectory(for account: AccountInfo) -> URL? {
    getRelPath(for: account)?.appendingPathComponent(Self.embeddedArtworksDir.path)
  }

  public func getOrCreateAbsoluteLyricsDirectory(for account: AccountInfo) -> URL? {
    getOrCreateSubDirectory(subDirectoryNames: getRelAccountPaths(
      for: account,
      dirName: Self.lyricsDir.path
    ))
  }

  public func getRelLyricsDirectory(for account: AccountInfo) -> URL? {
    getRelPath(for: account)?.appendingPathComponent(Self.lyricsDir.path)
  }

  public func getAccounts() -> [AccountInfo] {
    var URLs = [URL]()
    var accountInfo = [AccountInfo]()
    var serverHashes = [String]()
    if let accountsDir = getOrCreateAbsoluteServerDirectory() {
      URLs = contentsOfDirectory(url: accountsDir)
    }
    // get all server hashes
    for url in URLs {
      let isDirectoryResourceValue: URLResourceValues
      do {
        isDirectoryResourceValue = try url.resourceValues(forKeys: [.isDirectoryKey])
      } catch {
        continue
      }
      guard isDirectoryResourceValue.isDirectory == true else {
        continue
      }
      serverHashes.append(url.lastPathComponent)
    }
    for serverHash in serverHashes {
      if let usersDir = getOrCreateAbsoluteUserDirectory(server: serverHash) {
        URLs = contentsOfDirectory(url: usersDir)
      }
      // get all users hashes for the server hashes
      for url in URLs {
        let isDirectoryResourceValue: URLResourceValues
        do {
          isDirectoryResourceValue = try url.resourceValues(forKeys: [.isDirectoryKey])
        } catch {
          continue
        }
        guard isDirectoryResourceValue.isDirectory == true else {
          continue
        }
        accountInfo.append(AccountInfo(
          serverHash: serverHash,
          userHash: url.lastPathComponent,
          apiType: .notDetected
        ))
      }
    }
    return accountInfo
  }

  func manualLyricsPath(for song: Song) -> URL? {
    guard let path = createRelPath(forLyricsOf: song, manual: true),
          fileExits(relFilePath: path) else { return nil }
    return path
  }

  public func createRelPath(forLyricsOf song: Song, manual: Bool = false) -> URL? {
    guard let ownerRelFilePath = createRelPath(for: song),
          let account = song.account
    else { return nil }
    var lyricsRelFilePath = ownerRelFilePath.deletingPathExtension()
      .appendingPathExtension(Self.lyricsFileExtension)
    let components = lyricsRelFilePath.standardized.pathComponents

    guard let directoryCount = getRelPath(for: account.info)?.standardized.pathComponents.count,
          components.count > directoryCount
    else { return nil }
    let trimmed = components.dropFirst(directoryCount)
    let newPath = NSString.path(withComponents: Array(trimmed))
    lyricsRelFilePath = URL(fileURLWithPath: newPath, isDirectory: false)

    guard let directory = getRelLyricsDirectory(for: account.info) else { return nil }
    let parent = manual ? directory.appendingPathComponent("manual") : directory
    return parent.appendingPathComponent(lyricsRelFilePath.path)
  }

  public func createRelPath(for playable: AbstractPlayable) -> URL? {
    guard !playable.playableManagedObject.id.isEmpty,
          let account = playable.account else { return nil }

    let fileExtension: String = {
      if let mimeType = playable.contentTypeTranscoded {
        return MimeFileConverter.getFilenameExtension(mimeType: mimeType)
      } else if let mimeType = playable.contentType {
        return MimeFileConverter.getFilenameExtension(mimeType: mimeType)
      } else {
        return MimeFileConverter.filenameExtensionUnknown
      }
    }()

    if playable.isSong {
      return getRelSongsDirectory(for: account.info)?
        .appendingPathComponent(playable.playableManagedObject.id)
        .appendingPathExtension(fileExtension)
    } else {
      return getRelPodcastEpisodesDirectory(for: account.info)?
        .appendingPathComponent(playable.playableManagedObject.id)
        .appendingPathExtension(fileExtension)
    }
  }

  public func createRelPath(
    for artworkRemoteInfo: ArtworkRemoteInfo,
    account: AccountInfo
  )
    -> URL? {
    guard !artworkRemoteInfo.id.isEmpty else { return nil }
    if !artworkRemoteInfo.type.isEmpty {
      return getRelArtworkDirectory(for: account)?.appendingPathComponent(artworkRemoteInfo.type)
        .appendingPathComponent(artworkRemoteInfo.id)
        .appendingPathExtension(Self.artworkFileExtension)
    } else {
      return getRelArtworkDirectory(for: account)?.appendingPathComponent(artworkRemoteInfo.id)
        .appendingPathExtension(Self.artworkFileExtension)
    }
  }

  public func createRelPath(for embeddedArtwork: EmbeddedArtwork) -> URL? {
    guard let owner = embeddedArtwork.owner,
          let ownerRelFilePath = createRelPath(for: owner),
          let account = embeddedArtwork.account
    else { return nil }
    var embeddedArtworkOwnerRelFilePath = ownerRelFilePath.deletingPathExtension()
      .appendingPathExtension(Self.artworkFileExtension)
    let components = embeddedArtworkOwnerRelFilePath.standardized.pathComponents

    guard let directoryCount = getRelPath(for: account.info)?.standardized.pathComponents.count,
          components.count > directoryCount
    else { return nil }
    let trimmed = components.dropFirst(directoryCount)
    let newPath = NSString.path(withComponents: Array(trimmed))
    embeddedArtworkOwnerRelFilePath = URL(fileURLWithPath: newPath, isDirectory: false)

    return getRelEmbeddedArtworkDirectory(for: account.info)?
      .appendingPathComponent(embeddedArtworkOwnerRelFilePath.path)
  }

  private static let activeLocationKey = "fmusic.cache.activeDirectory"
  private static let requestedLocationKey = "fmusic.cache.nextDirectory"

  public static func requestLocation(_ folder: URL?) {
    if let folder { UserDefaults.standard.set(folder, forKey: requestedLocationKey) }
    else { UserDefaults.standard.removeObject(forKey: requestedLocationKey) }
  }

  public static var requestedLocation: URL? {
    UserDefaults.standard.url(forKey: requestedLocationKey)
  }

  /// Run before the singleton is constructed. Switch only after a complete copy.
  public static func prepareLocation() throws {
    let defaults = UserDefaults.standard
    let fm = FileManager.default
    guard let identifier = Bundle.main.bundleIdentifier else { return }
    let standard = try fm.url(for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      .appendingPathComponent(identifier)
    let current = defaults.url(forKey: activeLocationKey) ?? standard
    if current != standard && !fm.isWritableFile(atPath: current.path) { throw CocoaError(.fileReadNoSuchFile) }
    guard let parent = requestedLocation else { return }
    let destination = try copyCache(from: current, into: parent)
    defaults.set(destination, forKey: activeLocationKey)
    requestLocation(nil)
  }

  static func copyCache(from source: URL, into parent: URL) throws -> URL {
    let root = source.resolvingSymlinksInPath().standardizedFileURL.path
    let folder = parent.resolvingSymlinksInPath().standardizedFileURL.path
    guard folder != root, !folder.hasPrefix(root + "/") else { throw CocoaError(.fileWriteInvalidFileName) }
    let destination = parent.appendingPathComponent("fmusic-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.copyItem(at: source, to: destination)
    return destination
  }

  public func getfmusicPath() -> String? {
    fmusicLibraryDirectory?.path
  }

  private static func validComponent(_ value: String) -> Bool {
    !value.isEmpty && value != "." && value != ".." && !value.contains("/") && !value.utf8.contains(0)
  }

  private static func isLink(_ url: URL) -> Bool {
    (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
  }

  // Local songs intentionally use leaf symlinks. Never follow a symlinked
  // parent when mutating a cache, or overwrite a link with downloaded bytes.
  private func accepts(_ file: URL, for account: AccountInfo, allowLink: Bool) -> Bool {
    guard file.isFileURL, let root = fmusicLibraryDirectory, let owner = getRelPath(for: account),
          !file.pathComponents.contains(".."), !file.path.utf8.contains(0) else { return false }
    let directory = root.appendingPathComponent(owner.path)
    guard isFileURLInsideDirectory(fileURL: file, directoryURL: directory) else { return false }
    var parent = root
    for component in file.pathComponents.dropFirst(root.pathComponents.count).dropLast() {
      parent.appendPathComponent(component)
      if Self.isLink(parent) { return false }
    }
    if Self.isLink(file) { return allowLink }
    var directoryFlag: ObjCBool = false
    return !FileManager.default.fileExists(atPath: file.path, isDirectory: &directoryFlag) || !directoryFlag.boolValue
  }

  public func getAbsolutefmusicPath(relFilePath: URL, account: AccountInfo? = nil) -> URL? {
    guard let root = fmusicLibraryDirectory, relFilePath.scheme == nil, relFilePath.host == nil,
          !relFilePath.path.hasPrefix("/"), !relFilePath.path.isEmpty,
          relFilePath.pathComponents.allSatisfy(Self.validComponent) else { return nil }
    let file = root.appendingPathComponent(relFilePath.path)
    if let account {
      guard accepts(file, for: account, allowLink: true) else { return nil }
    } else {
      var parent = root
      for component in relFilePath.pathComponents.dropLast() {
        parent.appendPathComponent(component)
        if Self.isLink(parent) { return nil }
      }
    }
    return file
  }

  public func fileExits(relFilePath: URL) -> Bool {
    guard let file = getAbsolutefmusicPath(relFilePath: relFilePath) else { return false }
    return FileManager.default.fileExists(atPath: file.path)
  }

  public func writeDataExcludedFromBackup(data: Data, to: URL, accountInfo: AccountInfo?) throws {
    let lock = accountInfo.map { fileLock(for: $0) }
    lock?.lock()
    defer { lock?.unlock() }
    if let owner = accountInfo {
      guard accepts(to, for: owner, allowLink: false) else { throw CocoaError(.fileWriteNoPermission) }
    }
    let subDir = to.deletingLastPathComponent()
    if createDirectoryIfNeeded(at: subDir) {
      try? markItemAsExcludedFromBackup(at: subDir)
    }
    let oldSize = accountInfo.flatMap { accountFileSize(at: to, accountInfo: $0) }
    try data.write(to: to, options: [.atomic])
    if let accountInfo, let newSize = accountFileSize(at: to, accountInfo: accountInfo) {
      adjustSize(by: newSize - (oldSize ?? 0), for: accountInfo)
    }
    try markItemAsExcludedFromBackup(at: to)
  }

  private func markItemAsExcludedFromBackup(at: URL) throws {
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    // Apply those values to the URL.
    var url = at
    try url.setResourceValues(values)
  }

  private func contentsOfDirectory(url: URL) -> [URL] {
    let contents = try? FileManager.default.contentsOfDirectory(
      at: url,
      includingPropertiesForKeys: [.isDirectoryKey]
    )
    return contents ?? [URL]()
  }

  private func directorySize(url: URL) -> Int64 {
    let contents: [URL]
    do {
      contents = try FileManager.default.contentsOfDirectory(
        at: url,
        includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey]
      )
    } catch {
      return 0
    }

    var size: Int64 = 0

    for url in contents {
      let isDirectoryResourceValue: URLResourceValues
      do {
        isDirectoryResourceValue = try url.resourceValues(forKeys: [.isDirectoryKey])
      } catch {
        continue
      }

      if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { continue }
      if isDirectoryResourceValue.isDirectory == true {
        size += directorySize(url: url)
      } else {
        if let fileSize = getFileSize(url: url) {
          size += fileSize
        }
      }
    }
    return size
  }

  nonisolated public func getFileSize(url: URL) -> Int64? {
    guard let fileSizeResourceValue = try? url.resourceValues(forKeys: [.fileSizeKey]),
          let intSize = fileSizeResourceValue.fileSize
    else { return nil }
    return Int64(intSize)
  }

  /// maximum file size that is allowed to load directly into memory to avoid memory overflow
  public static let maxFileSizeToHandleDataInMemory = 50_000_000

  public func getFileDataIfNotToBig(
    url: URL?,
    maxFileSize: Int = maxFileSizeToHandleDataInMemory
  )
    -> Data? {
    guard let fileURL = url,
          let fileSize = getFileSize(url: fileURL),
          fileSize < maxFileSize
    else { return nil }
    return try? Data(contentsOf: fileURL)
  }
}

// Capture the directory entry itself (including dangling links), not its target.
struct CacheRemoval: Codable, Equatable {
  let relative: String
  let inode: UInt64
  let volume: UInt64
  let bytes: UInt64
  let modified: Date
  let created: Date

  init?(file: URL, relative: String) {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
          let type = attrs[.type] as? FileAttributeType, type == .typeRegular || type == .typeSymbolicLink,
          let inode = attrs[.systemFileNumber] as? NSNumber,
          let volume = attrs[.systemNumber] as? NSNumber,
          let size = attrs[.size] as? NSNumber,
          let modified = attrs[.modificationDate] as? Date,
          let created = attrs[.creationDate] as? Date else { return nil }
    self.relative = relative
    self.inode = inode.uint64Value
    self.volume = volume.uint64Value
    self.bytes = size.uint64Value
    self.modified = modified
    self.created = created
  }
}

extension CacheFileManager {
  // Only stale song files are retried across scans. Never accept a journal
  // entry pointing to an offline copy, artwork or a different account.
  func finishRemovals(_ pending: [CacheRemoval], for owner: AccountInfo, retaining: Set<String>) {
    let lock = fileLock(for: owner)
    lock.lock()
    defer { lock.unlock() }
    guard let root = getOrCreateAbsoluteAccountDirectory(for: owner),
          let songs = getRelSongsDirectory(for: owner) else { return }
    let journal = root.appendingPathComponent(".pending-song-cleanup.json")
    guard accepts(journal, for: owner, allowLink: false) else { return }
    let prior = (try? JSONDecoder().decode([CacheRemoval].self, from: Data(contentsOf: journal))) ?? []
    guard !pending.isEmpty || !prior.isEmpty else { return }
    var retry = [CacheRemoval]()
    for ticket in prior + pending {
      guard !retaining.contains(ticket.relative),
            let relative = URL(string: ticket.relative),
            relative.deletingLastPathComponent().path == songs.path,
            let file = getAbsolutefmusicPath(relFilePath: relative, account: owner),
            ticket == CacheRemoval(file: file, relative: ticket.relative) else { continue }
      playbackLock.withLock {
        if playingPaths.contains(file.standardizedFileURL.path) { retry.append(ticket); return }
        do { try removeItem(at: file, accountInfo: owner) }
        catch { retry.append(ticket) }
      }
    }
    if retry != prior {
      do { try JSONEncoder().encode(retry).write(to: journal, options: .atomic) }
      catch { NSLog("Unable to save deferred cache cleanup (%d entries)", retry.count) }
    }
  }
}
