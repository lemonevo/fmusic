//
//  FileSourceLibraryWriter.swift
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

import CoreData
import CryptoKit
import Foundation

// MARK: - FileSourceMediaItem

protocol FileSourceMediaItem: Sendable {
  var songID: String { get }
  var albumID: String { get }
  var title: String { get }
  var artistName: String { get }
  var albumArtistName: String? { get }
  var albumName: String { get }
  var genreName: String? { get }
  var year: Int { get }
  var track: Int { get }
  var duration: Int { get }
  var size: Int { get }
  var bitrate: Int { get }
  var replayGain: Float { get }
  var contentType: String { get }
  var artwork: Data? { get }
  var lyrics: String? { get }
  var addedDate: Date { get }
  /// Path stored in `Song.url`: relative for local folders, remote for WebDAV.
  var playablePath: String { get }
  /// Source file for local folders, used to create the cache symlink.
  var localFileURL: URL? { get }
  /// Prefix for generated artist/genre IDs ("local" or "webdav").
  var idScope: String { get }
}

// MARK: - FileSourceLibraryWriter

/// Shared Core Data writer for file based sources.
enum FileSourceLibraryWriter {
  static func write<Item: FileSourceMediaItem>(
    items: [Item],
    account: Account,
    accountInfo: AccountInfo,
    library: LibraryStorage,
    cacheFileManager: CacheFileManager
  ) {
    var artistsByName = [String: Artist]()
    for artist in library.getArtists(for: account) {
      artistsByName[artist.name.lowercased()] = artist
    }
    var albumsByID = [String: Album]()
    for album in library.getAlbums(for: account) {
      albumsByID[album.id] = album
    }
    var genresByName = [String: Genre]()
    for genre in library.getGenres(for: account) {
      genresByName[genre.name.lowercased()] = genre
    }
    // Loading the existing songs once turns the per-item lookup below into a
    // dictionary hit; a full scan otherwise issued one fetch per file.
    let moved = Dictionary(items.filter { $0.idScope == "local" }.map { ($0.songID, $0.playablePath) },
                           uniquingKeysWith: { first, _ in first })
    var songsByFile = [Identity: Song]()
    for song in library.getSongs(for: account) {
      guard let path = moved[song.id] ?? song.url else { continue }
      let file = Identity(id: song.id, path: Data(path.utf8))
      if let current = songsByFile[file], preferred(current, over: song) { continue }
      songsByFile[file] = song
    }
    var artworkAlbumIDs = Set<String>()

    func resolveArtist(_ name: String, scope: String) -> Artist {
      let key = name.lowercased()
      if let existing = artistsByName[key] { return existing }
      let created = library.createArtist(account: account)
      created.id = stableID(prefix: "\(scope)_artist_", value: key)
      created.name = name
      created.remoteStatus = .available
      artistsByName[key] = created
      return created
    }

    let overrides = MetadataOverrideStore.scoped(accountInfo)
    let edits = items.map { LibraryPreferences.edit(accountInfo, $0.songID) }
    let resolved = zip(items, edits).map { item, edit in
      guard let edit else {
        let identity = Identity(id: item.songID, path: Data(item.playablePath.utf8))
        return resolvedMetadata(for: item, store: overrides, existing: songsByFile[identity])
      }
      return ResolvedMetadata(title: edit.fields.title, artistName: edit.fields.artist,
                              albumName: edit.fields.album, albumID: edit.albumID)
    }
    // Reuse an old album only if *all* its songs were read and map to the same
    // release. This retains album-level history and custom covers on upgrades.
    var destinations = [String: String]()
    for (item, metadata) in zip(items, resolved) {
      destinations[item.songID] = metadata.albumID
    }
    let legacyAlbums = albumsByID.values.filter { album in
      ["local", "webdav", "opened"].contains { scope in
        album.id.hasPrefix("\(scope)_album_") && !album.id.hasPrefix("\(scope)_album_v2_")
      }
    }
    for old in legacyAlbums {
      let members = old.songs
      guard let first = members.first, let target = destinations[first.id], albumsByID[target] == nil,
            members.allSatisfy({ destinations[$0.id] == target }) else { continue }
      albumsByID.removeValue(forKey: old.id)
      old.id = target
      albumsByID[target] = old
    }

    for ((item, metadata), edit) in zip(zip(items, resolved), edits) {
      let credits = ArtistCredits(metadata.artistName)
      let artist = resolveArtist(credits.names[0], scope: item.idScope)
      let albumArtist = (edit == nil ? item.albumArtistName : edit?.albumArtist).map { resolveArtist(ArtistCredits($0).names[0], scope: item.idScope) } ?? artist

      let genre: Genre?
      if let genreName = item.genreName, !genreName.isEmpty {
        let genreKey = genreName.lowercased()
        if let existing = genresByName[genreKey] {
          genre = existing
        } else {
          let created = library.createGenre(account: account)
          created.id = stableID(prefix: "\(item.idScope)_genre_", value: genreKey)
          created.name = genreName
          created.remoteStatus = .available
          genresByName[genreKey] = created
          genre = created
        }
      } else {
        genre = nil
      }

      let album: Album
      if let existing = albumsByID[metadata.albumID] {
        album = existing
        if album.name != metadata.albumName { album.name = metadata.albumName }
      } else {
        let created = library.createAlbum(account: account)
        created.id = metadata.albumID
        created.name = metadata.albumName
        created.remoteStatus = .available
        albumsByID[metadata.albumID] = created
        album = created
      }
      album.artist = albumArtist
      album.genre = genre
      if album.year == 0 { album.year = item.year }
      album.isSongsMetaDataSynced = true

      let song: Song
      let file = Identity(id: item.songID, path: Data(item.playablePath.utf8))
      if let existing = songsByFile[file] {
        song = existing
      } else {
        song = library.createSong(account: account)
        song.id = item.songID
        songsByFile[file] = song
      }
      song.title = metadata.title
      credits.assign(to: song) { resolveArtist($0, scope: item.idScope) }
      if let previous = song.album, previous.objectID != album.objectID {
        // Migrate the user's album marks without copying a possibly unrelated cover.
        if previous.isFavorite {
          album.isFavorite = true
          if album.starredDate == nil { album.starredDate = previous.starredDate }
        }
        if album.managedObject.rating == 0 { album.managedObject.rating = previous.managedObject.rating }
        if song.artwork?.managedObject == previous.artwork?.managedObject { song.artwork = nil }
      }
      song.album = album
      song.genre = genre
      song.track = item.track
      song.year = edit?.fields.year ?? item.year
      song.remoteDuration = item.duration
      song.size = item.size
      song.bitrate = item.bitrate
      song.replayGainTrackGain = item.replayGain
      song.contentType = item.contentType
      song.url = item.playablePath
      song.addedDate = item.addedDate
      song.remoteStatus = .available

      if let sourceURL = item.localFileURL,
         let relFilePath = cacheFileManager.createRelPath(for: song),
         let absoluteFilePath = cacheFileManager
         .getAbsolutefmusicPath(relFilePath: relFilePath, account: accountInfo) {
        cacheFileManager.createDirectoryIfNeeded(at: absoluteFilePath.deletingLastPathComponent())
        let manager = FileManager.default
        let link = absoluteFilePath.path
        if let old = try? manager.destinationOfSymbolicLink(atPath: link), old != sourceURL.path {
          // Never replace a regular cache file. Retarget only after the database commit.
          library.onCommit {
            guard (try? manager.destinationOfSymbolicLink(atPath: link)) == old else { return }
            let temporary = absoluteFilePath.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            try manager.createSymbolicLink(at: temporary, withDestinationURL: sourceURL)
            if rename(temporary.path, link) != 0 { throw CocoaError(.fileWriteUnknown) }
          }
          song.relFilePath = relFilePath
        } else {
          if !manager.fileExists(atPath: link) {
            try? manager.createSymbolicLink(at: absoluteFilePath, withDestinationURL: sourceURL)
          }
          song.relFilePath = manager.fileExists(atPath: link) ? relFilePath : nil
        }
      }

      _ = writeLyrics(item.lyrics, for: song, accountInfo: accountInfo, files: cacheFileManager)
      if let data = item.artwork,
         writeTrackCover(data, song: song, account: account, library: library, files: cacheFileManager) {
        if artworkAlbumIDs.insert(metadata.albumID).inserted {
          album.artwork = song.artwork
          artist.artwork = song.artwork
        }
      } else {
        song.artwork = album.artwork
      }
    }
  }

  static func writeLyrics(
    _ lyrics: String?, for song: Song, accountInfo: AccountInfo, files: CacheFileManager,
    replacingSidecar: Bool = false
  ) -> Bool {
    if let manual = files.manualLyricsPath(for: song) {
      song.lyricsRelFilePath = manual
      return true
    }
    guard let lyrics else { return true }
    guard let path = files.createRelPath(forLyricsOf: song),
          let url = files.getAbsolutefmusicPath(relFilePath: path, account: accountInfo) else { return false }
    if replacingSidecar || LyricsTextParser.isWordTimed(lyrics) || !LyricsTextParser.isWordTimed(fileURL: url) {
      do {
        try files.writeDataExcludedFromBackup(data: Data(lyrics.utf8), to: url, accountInfo: accountInfo)
      } catch { return false }
    }
    song.lyricsRelFilePath = path
    return true
  }

  // Separate track art survives album regrouping. Identical images share a single file per account.
  static func writeTrackCover(_ data: Data, song: Song, account: Account, library: LibraryStorage,
                              files: CacheFileManager) -> Bool {
    let remote = ArtworkRemoteInfo(id: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), type: "trackCover")
    guard let path = files.createRelPath(for: remote, account: account.info),
          let url = files.getAbsolutefmusicPath(relFilePath: path, account: account.info) else { return false }
    if !FileManager.default.fileExists(atPath: url.path) {
      do { try files.writeDataExcludedFromBackup(data: data, to: url, accountInfo: account.info) }
      catch { return false }
    }
    let art = library.getArtwork(for: account, remoteInfo: remote) ?? library.createArtwork(account: account)
    art.remoteInfo = remote
    art.relFilePath = path
    art.status = .CustomImage
    song.artwork = art
    return true
  }

  static func writeCover(
    _ data: Data, for album: Album, account: Account, library: LibraryStorage, files: CacheFileManager
  ) -> Bool {
    let remote = ArtworkRemoteInfo(id: album.id, type: "album")
    guard let path = files.createRelPath(for: remote, account: account.info),
          let url = files.getAbsolutefmusicPath(relFilePath: path, account: account.info) else { return false }
    do {
      try files.writeDataExcludedFromBackup(data: data, to: url, accountInfo: account.info)
    } catch { return false }
    let artwork = library.getArtwork(for: account, remoteInfo: remote) ?? library.createArtwork(account: account)
    artwork.remoteInfo = remote
    artwork.relFilePath = path
    artwork.status = .CustomImage
    album.artwork = artwork
    return true
  }

  private struct ResolvedMetadata {
    let title: String
    let artistName: String
    let albumName: String
    let albumID: String
  }

  /// A persisted online result fills an unknown album on later full scans.
  /// Real file or lyric tags always win, so a corrected file is never held
  /// back by an old lookup.
  private static func resolvedMetadata(for item: FileSourceMediaItem, store: MetadataOverrideStore, existing: Song?) -> ResolvedMetadata {
    guard LibraryHealth.unknown(item.albumName, artist: false),
          let override = store.confirmedOverride(for: item.songID, existing: existing),
          let albumName = override.album?
          .trimmingCharacters(in: .whitespacesAndNewlines),
          !albumName.isEmpty
    else {
      return ResolvedMetadata(
        title: item.title,
        artistName: item.artistName,
        albumName: LibraryHealth.unknown(item.albumName, artist: false) ? "Unknown Album" : item.albumName,
        albumID: LibraryHealth.unknown(item.albumName, artist: false) ? isolatedID(item.idScope, item.songID) : item.albumID
      )
    }
    func cleaned(_ value: String?) -> String? {
      let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed?.isEmpty == false ? trimmed : nil
    }
    let artistName = cleaned(override.artist) ?? item.artistName
    let title = cleaned(override.title) ?? item.title
    let albumKey = Self.albumKey(
      albumName: albumName, artist: artistName, albumArtist: item.albumArtistName,
      directory: (item.playablePath as NSString).deletingLastPathComponent
    )
    return ResolvedMetadata(
      title: title,
      artistName: artistName,
      albumName: albumName,
      albumID: albumID(scope: item.idScope, key: albumKey)
    )
  }

  @discardableResult
  static func removeStaleEntries(
    library: LibraryStorage,
    account: Account,
    activeSongPaths: Set<String>,
    localIDs: [String: String]? = nil, protectedPaths: Set<String> = [],
    cacheFileManager: CacheFileManager
  ) -> Int {
    var removed = 0
    let info = account.info
    var pending = [CacheRemoval]()
    var retained = Set<String>()
    for song in library.getSongs(for: account) {
      let active = song.url.map { path in
        if let localIDs, song.id.hasPrefix("local_song_") {
          return protectedPaths.contains(path) || localIDs[path] == song.id
        }
        return activeSongPaths.contains(path)
      } ?? true
      guard !song.isSavedOffline, let url = song.url, !active else {
        if let path = song.relFilePath { retained.insert(path.path) }
        continue
      }
      // Songs opened directly from Finder are not part of the scanned folder;
      // keep them while the underlying local file still exists, and prune them once deleted.
      if let openedFileURL = OpenedFileSource.fileURL(from: url) {
        if FileManager.default.fileExists(atPath: openedFileURL.path) {
          if let path = song.relFilePath { retained.insert(path.path) }
          continue
        }
        library.onCommit { OpenedFileBookmarkStore.shared.forget(fileURL: openedFileURL) }
      }
      if let path = song.relFilePath,
         let file = cacheFileManager.getAbsolutefmusicPath(relFilePath: path, account: info),
         let ticket = CacheRemoval(file: file, relative: path.path) {
        pending.append(ticket)
      }
      library.deleteSong(song)
      removed += 1
    }
    library.onCommit {
      cacheFileManager.finishRemovals(pending, for: info, retaining: retained)
    }
    for album in library.getAlbums(for: account) where album.songs.isEmpty {
      library.deleteAlbum(album: album)
    }
    for artist in library.getArtists(for: account)
      where artist.albums.isEmpty && artist.songs.isEmpty {
      library.deleteArtist(artist: artist)
    }
    for genre in library.getGenres(for: account)
      where genre.albums.isEmpty && genre.songs.isEmpty {
      library.deleteGenre(genre)
    }
    return removed
  }

  static func isolatedID(_ scope: String, _ song: String) -> String {
    albumID(scope: scope, key: "untagged:\(song)")
  }

  // A directory of loose files has no shared release identity. An old shared
  // picture cannot safely be attributed to any particular track.
  @discardableResult
  static func repairGroups(account: Account, library: LibraryStorage) -> Bool {
    let albums = library.getAlbums(for: account)
    var index = [String: Album]()
    for album in albums { index[album.id] = album }
    var changed = false
    for old in albums {
      guard let scope = ["webdav", "local", "opened"].first(where: { old.id.hasPrefix($0 + "_album_") }),
            let title = old.managedObject.name, old.chosenCover == nil else { continue }
      let unknown = LibraryHealth.unknown(title, artist: false)
      let owner = (old.managedObject.songs?.firstObject as? SongMO)?.artistDisplay ?? old.artist?.name ?? ""
      let names = (old.managedObject.songs?.firstObject as? SongMO).map {
        Song(managedObject: $0).performers.map(\.name)
      } ?? ArtistCredits(owner).names
      guard unknown || (names.count > 1 && (old.artist?.name == owner || old.artist?.name == names.first)) else { continue }
      let members = old.songs.compactMap(\.asSong)
      guard !members.isEmpty, !members.contains(where: { $0.hasManualMetadata }) else { continue }
      if unknown {
        if members.count == 1 && old.id == isolatedID(scope, members[0].id) { continue }
        for song in members {
          let id = isolatedID(scope, song.id)
          guard old.id != id else { continue }
          let target = index[id] ?? library.createAlbum(account: account)
          target.id = id
          target.name = "Unknown Album"
          target.artist = song.artist
          target.remoteStatus = .available
          target.isSongsMetaDataSynced = true
          if old.isFavorite { target.isFavorite = true }
          if members.count == 1 { target.artwork = old.artwork }
          else if song.artwork?.managedObject != old.artwork?.managedObject { target.artwork = song.artwork }
          song.album = target
          if song.artwork?.remoteInfo.type != "trackCover" { song.artwork = target.artwork }
          index[id] = target
          changed = true
        }
      } else {
        // Require an existing solo release in the same folder, with the
        // same title and lead artist. Keep each track's full performer credit.
        let lead = names[0].trimmingCharacters(in: .whitespaces)
        guard !LibraryHealth.unknown(lead, artist: true), let path = members.first?.url else { continue }
        let key = albumKey(albumName: title, artist: lead, albumArtist: nil,
                           directory: (path as NSString).deletingLastPathComponent)
        guard let target = index[albumID(scope: scope, key: key)], target.objectID != old.objectID,
              target.artist?.name.caseInsensitiveCompare(lead) == .orderedSame,
              target.year == 0 || old.year == 0 || target.year == old.year,
              members.allSatisfy({ $0.artistDisplay == owner }) else { continue }
        if old.isFavorite { target.isFavorite = true }
        if target.starredDate == nil { target.starredDate = old.starredDate }
        if target.managedObject.rating == 0 { target.managedObject.rating = old.managedObject.rating }
        if target.artwork == nil { target.artwork = old.artwork }
        for song in members {
          song.album = target
          if let art = target.artwork, song.artwork?.remoteInfo.type != "trackCover" { song.artwork = art }
        }
        changed = true
      }
      if old.songs.isEmpty {
        index[old.id] = nil
        library.deleteAlbum(album: old)
      }
    }
    return changed
  }

  static func updateArtistStatistics(account: Account, library: LibraryStorage) {
    let artists = library.getArtists(for: account)
    for artist in artists {
      let songs = artist.songs
      let albums = artist.albums
      artist.remoteAlbumCount = albums.count
      artist.remoteDuration = songs.reduce(0) { $0 + $1.duration }
      artist.managedObject.albumCount = Int16(clamping: albums.count)
      artist.managedObject.songCount = Int16(clamping: songs.count)
      if artist.artwork?.imagePath == nil {
        artist.artwork = albums.first { $0.artwork?.imagePath != nil }?.artwork
          ?? songs.first { $0.artwork?.imagePath != nil }?.artwork
      }
    }
  }

  static func updateDenormalizedValues(account: Account, library: LibraryStorage) {
    repairGroups(account: account, library: library)
    let albums = library.getAlbums(for: account)
    for album in albums {
      album.remoteDuration = album.songs.reduce(0) { $0 + $1.duration }
      album.managedObject.songCount = Int16(clamping: album.songs.count)
      if let albumArtwork = album.artwork, albumArtwork.imagePath != nil {
        for song in album.songs where song.artwork?.imagePath == nil {
          song.artwork = albumArtwork
        }
      }
    }

    let sortedAlbums = albums.sorted { lhs, rhs in
      let lhsDate = lhs.songs.compactMap { $0.asSong?.addedDate }.max() ?? .distantPast
      let rhsDate = rhs.songs.compactMap { $0.asSong?.addedDate }.max() ?? .distantPast
      return lhsDate > rhsDate
    }
    for (index, album) in sortedAlbums.enumerated() {
      album.updateIsNewestInfo(index: index + 1)
      album.updateIsRecentInfo(index: index + 1)
    }

    updateArtistStatistics(account: account, library: library)

    for genre in library.getGenres(for: account) {
      genre.managedObject.songCount = Int16(clamping: genre.songs.count)
      genre.managedObject.albumCount = Int16(clamping: genre.albums.count)
      genre.managedObject.artistCount = Int16(clamping: genre.artists.count)
    }
  }

  /// Strips trailing release-type qualifiers such as `[EP]`, `(EP)`, `- EP`,
  /// `[Single]`, `(Single)`, `- Single`, `[单曲]`, `（EP）`, `【EP】` when a
  /// non-empty base album name remains.
  static func strippedReleaseSuffix(_ name: String) -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return trimmed }
    let pattern = #"(?i)(?:\s*(?:[\[\(（【]\s*(?:ep|single|单曲|單曲|mini\s*album)\s*[\]\)）】]|[-–—]\s*(?:ep|single|单曲|單曲)))\s*$"#
    var current = trimmed
    while let range = current.range(of: pattern, options: .regularExpression) {
      let candidate = String(current[..<range.lowerBound])
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !candidate.isEmpty else { break }
      current = candidate
    }
    return current
  }

  static func albumID(scope: String, key: String) -> String {
    stableID(prefix: "\(scope)_album_v2_", value: key)
  }

  /// Keep editions and source folders distinct. A disc subdirectory is part of its
  /// parent release. Album Artist takes precedence over the performer on compilations.
  static func albumKey(
    albumName: String?, artist: String, albumArtist: String?, directory: String
  ) -> String {
    func normalized(_ text: String) -> String {
      text.precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace)
        .joined(separator: " ").lowercased()
    }
    let title = normalized(albumName ?? "")
    guard !["", "unknown album", "未知专辑", "未知專輯"].contains(title) else {
      return "path:\(directory)"
    }
    let owner = normalized((LyricMetadataTags.firstNonEmpty(albumArtist, artist) ?? "")
      .replacingOccurrences(of: "\0", with: ", "))
    let folder = directory as NSString
    let disc = folder.lastPathComponent.range(
      of: #"(?i)^(?:cd|disc|disk)[\s._-]*[0-9]+$"#, options: .regularExpression
    ) != nil
    let release = disc ? folder.deletingLastPathComponent : directory
    // Lengths avoid collisions when a tag or path itself contains a separator.
    return [title, owner, release].map { "\($0.utf8.count):\($0)" }.joined()
  }

  /// Only identical stored paths and IDs in the same account prove a duplicate.
  /// Case, percent escapes and differently encoded file names may denote distinct files.
  static func deduplicateSongs(account: Account, library: LibraryStorage) {
    mergeDuplicateRows(library.getSongs(for: account), library: library)
  }

  private struct Identity: Hashable {
    let id: String
    let path: Data
  }

  private static func preferred(_ lhs: Song, over rhs: Song) -> Bool {
    if lhs.isSavedOffline != rhs.isSavedOffline { return lhs.isSavedOffline }
    if lhs.isCached != rhs.isCached { return lhs.isCached }
    if lhs.playCount != rhs.playCount { return lhs.playCount > rhs.playCount }
    return lhs.objectID.uriRepresentation().absoluteString < rhs.objectID.uriRepresentation().absoluteString
  }

  static func mergeDuplicateRows(_ songs: [Song], library: LibraryStorage) {
    var firstByFile = [Identity: Song]()
    var groups = [Identity: [Song]]()
    for song in songs {
      guard !song.id.isEmpty, let path = song.url, !path.isEmpty else { continue }
      let file = Identity(id: song.id, path: Data(path.utf8))
      if let first = firstByFile[file] {
        groups[file, default: [first]].append(song)
      } else {
        firstByFile[file] = song
      }
    }
    for group in groups.values where group.count > 1 {
      guard !group.contains(where: { song in
        guard let download = song.managedObject.download else { return false }
        return download.finishDate == nil && download.errorDate == nil
      }) else { continue }
      let ordered = group.sorted { preferred($0, over: $1) }
      guard let primary = ordered.first else { continue }
      for duplicate in ordered.dropFirst() {
        let source = duplicate.managedObject
        let target = primary.managedObject
        source.passOwnership(to: target)
        if target.searchHistory == nil { target.searchHistory = source.searchHistory }
        if primary.lyricsRelFilePath == nil { primary.lyricsRelFilePath = duplicate.lyricsRelFilePath }
        if primary.artwork == nil { primary.artwork = duplicate.artwork }
        if duplicate.isFavorite { primary.isFavorite = true }
        if primary.starredDate == nil { primary.starredDate = duplicate.starredDate }
        target.rating = max(target.rating, source.rating)
        // Two rows may be copies of the same history. Do not double-count it.
        primary.playCount = max(primary.playCount, duplicate.playCount)
        if (duplicate.lastTimePlayed ?? .distantPast) > (primary.lastTimePlayed ?? .distantPast) {
          primary.lastTimePlayed = duplicate.lastTimePlayed
          target.playProgress = source.playProgress
        }
        library.deleteSong(duplicate)
      }
    }
  }

  static func stableID(prefix: String, value: String) -> String {
    let digest = SHA256.hash(data: Data(value.utf8))
    let hex = digest.prefix(10).map { String(format: "%02x", $0) }.joined()
    return prefix + hex
  }
}

/// Only new accounts opt in. Grow batches geometrically because each write
/// rebuilds lookup tables. Leave the last batch and all cleanup to the final pass.
struct InitialImportBatches {
  private(set) var saved: Int

  init(saved: Int = 0) { self.saved = saved }

  func pending(count: Int, hasMore: Bool) -> Range<Int>? {
    let threshold = saved == 0 ? 6 : max(48, saved * 3)
    return hasMore && count >= threshold ? saved..<count : nil
  }

  @MainActor
  mutating func flush<Item: FileSourceMediaItem>(
    _ items: [Item], hasMore: Bool, callbacks: SyncCallbacks?,
    storage: PersistentStorage, id: NSManagedObjectID, info: AccountInfo
  ) async throws {
    guard let bridge = callbacks as? LibrarySyncProgressBridge, bridge.batchSaved != nil,
          let range = pending(count: saved + items.count, hasMore: hasMore) else { return }
    try Task.checkCancellation()
    guard storage.settings.accounts.allAccounts.contains(info) else { throw CancellationError() }
    let batch = items
    let cache = CacheFileManager.shared
    try await storage.async.perform { companion in
      try Task.checkCancellation()
      let account = companion.library.getAccount(managedObjectId: id)
      FileSourceLibraryWriter.write(items: batch, account: account, accountInfo: info,
                                    library: companion.library, cacheFileManager: cache)
      FileSourceLibraryWriter.updateDenormalizedValues(account: account, library: companion.library)
    }
    saved = range.upperBound
    bridge.batchSaved?()
  }
}
