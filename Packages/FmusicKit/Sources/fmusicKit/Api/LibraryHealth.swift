import CoreData
import Foundation

/// A read-only snapshot. Never send context-bound wrappers to the main thread.
public struct LibraryHealth: Sendable {
  public enum Issue: CaseIterable, Sendable {
    case localUnavailable, remoteReview, missingCache, missingOffline
    case missingCover, missingLyrics, unknownArtist, unknownAlbum, uncertainMetadata
  }

  public let total: Int
  public let groups: [SongVersionGroup]
  public let unresolvedGroups: Int
  private var matches = [Issue: Set<NSManagedObjectID>]()
  public func ids(_ issue: Issue) -> Set<NSManagedObjectID> { matches[issue] ?? [] }

  static func unknown(_ raw: String?, artist: Bool) -> Bool {
    let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    if ["", "unknown", "n/a", "未知", "null"].contains(value) { return true }
    return artist
      ? ["unknown artist", "未知艺人", "未知艺术家", "未知歌手", "未知藝人", "未知藝術家"].contains(value)
      : ["unknown album", "未知专辑", "未知專輯", "netmusic"].contains(value)
  }

  static func readable(_ file: URL?, expected: Int = 0) -> Bool {
    guard let file, FileManager.default.isReadableFile(atPath: file.path),
          let attrs = try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    else { return false }
    return attrs.isRegularFile == true && (attrs.fileSize ?? 0) > 0 && (expected <= 0 || attrs.fileSize == expected)
  }

  init(songs: [Song], info: AccountInfo, files: CacheFileManager, report: WebDAVReport?) throws {
    let owned = songs.filter { $0.account?.info == info && !$0.managedObject.isDeleted }
    total = owned.count
    groups = SongVersionGroup.find(owned, account: info)
    let choices = SongVersionGroup.Selection(for: info)
    unresolvedGroups = groups.filter { !choices.isIgnored($0) && choices.preferredID($0) == nil }.count
    var remote = report?.heldPaths ?? []
    for failure in report?.failures ?? [] where failure.kind == "audio" { remote.insert(failure.key) }
    var images = [String: Bool]()
    let store = MetadataOverrideStore.scoped(info)
    for song in owned {
      try Task.checkCancellation()
      let id = song.objectID
      let album = song.album
      let artistName = song.artistDisplay
      let albumName = album?.managedObject.name
      if Self.unknown(artistName, artist: true) { matches[.unknownArtist, default: []].insert(id) }
      if Self.unknown(albumName, artist: false) { matches[.unknownAlbum, default: []].insert(id) }
      // Older records include provider bonuses. 85 is an identity score, not a probability.
      if !song.hasManualMetadata, let match = store.confirmedOverride(for: song.id, existing: song),
         match.album == albumName, match.confidence < 85 {
        matches[.uncertainMetadata, default: []].insert(id)
      }
      let cover = song.chosenCover ?? album?.chosenCover ?? song.artwork?.imagePath
        ?? song.embeddedArtwork?.imagePath ?? album?.artwork?.imagePath
      if let cover, images[cover] == nil {
        images[cover] = ArtworkImageEncoder.pixelSize(atPath: cover) != nil
      }
      if cover.flatMap({ images[$0] }) != true { matches[.missingCover, default: []].insert(id) }
      let lyrics = files.manualLyricsPath(for: song) ?? song.lyricsRelFilePath
      if !Self.readable(lyrics.flatMap { files.getAbsolutefmusicPath(relFilePath: $0) }) {
        matches[.missingLyrics, default: []].insert(id)
      }

      let local = song.relFilePath.flatMap { files.getAbsolutefmusicPath(relFilePath: $0) }
      if song.id.hasPrefix("webdav_song_") {
        if song.url.map(remote.contains) == true { matches[.remoteReview, default: []].insert(id) }
        // Uncached streaming tracks are normal. Do not issue per-track network probes.
        if song.isSavedOffline {
          if !Self.readable(local, expected: song.size) { matches[.missingOffline, default: []].insert(id) }
        } else if let local, !FileManager.default.fileExists(atPath: local.path) {
          matches[.missingCache, default: []].insert(id)
        }
      } else if song.id.hasPrefix("local_song_") || song.id.hasPrefix("opened_song_") {
        if !Self.readable(local) { matches[.localUnavailable, default: []].insert(id) }
      }
    }
  }
}
