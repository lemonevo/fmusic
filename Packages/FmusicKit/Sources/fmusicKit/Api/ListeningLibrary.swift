import CoreData
import Foundation

public enum ListeningList: String, CaseIterable, Sendable {
  case history = "播放历史"
  case week = "近 7 天播放"
  case month = "近 30 天播放"
  case frequent = "常听歌曲"
  case added = "最近添加"
  case unheard = "从未播放"
  case forgotten = "久未播放的喜爱歌曲"

  public static let changed = Notification.Name("fmusic.listeningHistoryChanged")

  public func songs(in db: CoreDataCompanion, account: Account, now: Date = Date()) throws -> [Song] {
    let request = SongMO.identifierSortedFetchRequest
    let played = #keyPath(SongMO.lastPlayedDate)
    let count = #keyPath(SongMO.playCount)
    let added = #keyPath(SongMO.addedDate)
    var filters = [db.library.getFetchPredicate(forAccount: account), SongMO.excludeServerDeleteUncachedSongsFetchPredicate]
    var sort = [NSSortDescriptor(key: played, ascending: false)]
    switch self {
    case .history:
      filters.append(NSPredicate(format: "%K != nil", played))
    case .week, .month:
      let start = now.addingTimeInterval(self == .week ? -604800 : -2592000)
      filters.append(NSPredicate(format: "%K >= %@ AND %K <= %@", played, start as NSDate, played, now as NSDate))
    case .frequent:
      filters.append(NSPredicate(format: "%K > 0", count))
      sort.insert(NSSortDescriptor(key: count, ascending: false), at: 0)
      request.fetchLimit = 100
    case .added:
      filters.append(NSPredicate(format: "%K != nil", added))
      sort = [NSSortDescriptor(key: added, ascending: false)]
      request.fetchLimit = 100
    case .unheard:
      filters.append(NSPredicate(format: "%K == 0 AND %K == nil", count, played))
      sort = [NSSortDescriptor(key: added, ascending: false)]
    case .forgotten:
      filters.append(NSPredicate(format: "isFavorite == YES AND %K < %@", played, now.addingTimeInterval(-2592000) as NSDate))
      sort = [NSSortDescriptor(key: played, ascending: true)]
    }
    request.fetchBatchSize = 128
    request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: filters)
    request.sortDescriptors = sort + [NSSortDescriptor(key: "id", ascending: true)]
    return try db.context.fetch(request).compactMap { Song(managedObject: $0) }
  }
}

public struct ListeningBackup: Codable, Sendable {
  struct Record: Codable, Sendable {
    let id: String
    let favorite: Bool
    let plays: Int
    let last: Date?
  }
  struct List: Codable, Sendable, Hashable {
    let name: String
    let songs: [String]
  }
  let version: Int
  let source: String
  let tracks: [Record]
  let albums: Set<String>
  let artists: Set<String>
  let lists: [List]
  private static let limit = 32 * 1024 * 1024

  public var summary: String {
    "\(lists.count) 个歌单，\(tracks.filter(\.favorite).count) 首喜爱歌曲，\(albums.count) 张喜爱专辑，\(artists.count) 位喜爱艺人，\(tracks.filter { $0.last != nil || $0.plays > 0 }.count) 首播放记录"
  }

  /// Propagate fetch errors instead of writing a partial backup as an empty library.
  private static func fetch<T: NSManagedObject>(_ request: NSFetchRequest<T>, in db: CoreDataCompanion,
                                               account: Account, matching filter: NSPredicate? = nil) throws -> [T] {
    var conditions = [db.library.getFetchPredicate(forAccount: account)]
    if let filter { conditions.append(filter) }
    request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: conditions)
    request.fetchBatchSize = 256
    return try db.context.fetch(request)
  }

  private static func playlists(_ db: CoreDataCompanion, account: Account) throws -> [List] {
    let objects = try fetch(PlaylistMO.fetchRequest(), in: db, account: account,
                            matching: PlaylistMO.excludeSystemPlaylistsFetchPredicate)
    return objects.compactMap { object in
      guard !object.id.hasPrefix(Playlist.smartPlaylistIdPrefix) else { return nil }
      let ids = object.items.compactMap { ($0.playable as? SongMO)?.id }
      return List(name: object.name ?? "", songs: ids)
    }
  }

  public static func capture(_ db: CoreDataCompanion, info: AccountInfo) throws -> Self {
    guard let account = db.library.getAccount(ident: info.ident) else { throw Failure.source }
    let activity = NSPredicate(format: "isFavorite == YES OR playCount > 0 OR lastPlayedDate != nil")
    let tracks = try fetch(SongMO.fetchRequest(), in: db, account: account, matching: activity).map {
      Record(id: $0.id, favorite: $0.isFavorite, plays: Int($0.playCount), last: $0.lastPlayedDate)
    }
    let favorite = NSPredicate(format: "isFavorite == YES")
    let albums = try fetch(AlbumMO.fetchRequest(), in: db, account: account, matching: favorite)
    let artists = try fetch(ArtistMO.fetchRequest(), in: db, account: account, matching: favorite)
    return try Self(version: 1, source: info.ident, tracks: tracks, albums: Set(albums.map(\.id)),
                    artists: Set(artists.map(\.id)), lists: playlists(db, account: account))
  }

  enum Failure: LocalizedError {
    case source, invalid, size
    var errorDescription: String? {
      switch self {
      case .source: return "音乐来源不一致，请切换到备份对应的账号并完成同步。"
      case .invalid: return "备份损坏或版本不受支持。"
      case .size: return "备份超过 32 MB，未进行写入。"
      }
    }
  }

  func validate(_ info: AccountInfo) throws {
    guard version == 1 else { throw Failure.invalid }
    guard source == info.ident else { throw Failure.source }
    guard lists.count <= 10000, lists.allSatisfy({ $0.songs.count <= Int(Int16.max) }) else { throw Failure.invalid }
    guard tracks.allSatisfy({ !$0.id.isEmpty && (0...Int(Int32.max)).contains($0.plays)
      && ($0.last ?? .distantPast) <= .distantFuture }),
      lists.allSatisfy({ !$0.name.isEmpty && !$0.songs.contains("") }) else { throw Failure.invalid }
  }

  public func write(to url: URL, info: AccountInfo) throws {
    try validate(info)
    let data = try JSONEncoder().encode(self)
    guard data.count <= Self.limit else { throw Failure.size }
    try data.write(to: url, options: .atomic)
  }

  public static func read(from url: URL, info: AccountInfo) throws -> Self {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    guard try file.seekToEnd() <= UInt64(limit) else { throw Failure.size }
    try file.seek(toOffset: 0)
    guard let data = try file.read(upToCount: limit + 1), data.count <= limit,
          let backup = try? JSONDecoder().decode(Self.self, from: data) else { throw Failure.invalid }
    try backup.validate(info)
    return backup
  }

  /// Use inside performAndGet. Stage all inserts together, without Playlist.append's intermediate save.
  public func merge(into db: CoreDataCompanion, info: AccountInfo) throws -> String {
    try validate(info)
    guard let account = db.library.getAccount(ident: info.ident) else { throw Failure.source }
    let requested = lists.reduce(into: Set(tracks.map(\.id))) { $0.formUnion($1.songs) }
    var songs = [String: Song]()
    for object in try Self.fetch(SongMO.fetchRequest(), in: db, account: account) where requested.contains(object.id) {
      songs[object.id] = Song(managedObject: object)
    }
    var missing = Set<String>()
    var created = 0
    for record in tracks {
      guard let song = songs[record.id] else { missing.insert(record.id); continue }
      if record.favorite { song.isFavorite = true }
      song.playCount = max(record.plays, song.playCount)
      if let date = record.last, date > (song.lastTimePlayed ?? .distantPast) { song.lastTimePlayed = date }
    }
    var absentAlbums = albums
    var absentArtists = artists
    for album in try Self.fetch(AlbumMO.fetchRequest(), in: db, account: account) where albums.contains(album.id) {
      album.isFavorite = true
      absentAlbums.remove(album.id)
    }
    for artist in try Self.fetch(ArtistMO.fetchRequest(), in: db, account: account) where artists.contains(artist.id) {
      artist.isFavorite = true
      absentArtists.remove(artist.id)
    }
    let current = try Self.playlists(db, account: account)
    var occupied = Set(current.map(\.name))
    var existing = current.reduce(into: [List: Int]()) { $0[$1, default: 0] += 1 }
    var nextSuffix = [List: Int]()
    var skipped = 0
    for list in lists {
      try Task.checkCancellation()
      let items = list.songs.compactMap { songs[$0] }
      if items.count != list.songs.count {
        missing.formUnion(list.songs.filter { songs[$0] == nil })
        skipped += 1
        continue
      }
      var candidate = list
      var suffix = nextSuffix[list, default: 1]
      while occupied.contains(candidate.name) && existing[candidate, default: 0] == 0 {
        candidate = List(name: "\(list.name)（恢复 \(suffix)）", songs: list.songs)
        suffix += 1
      }
      // Consume one match per original playlist, including intentionally identical copies.
      if existing[candidate, default: 0] > 0 {
        existing[candidate, default: 0] -= 1
        if existing[candidate] == 0 { nextSuffix[list] = suffix }
        continue
      }
      nextSuffix[list] = suffix
      occupied.insert(candidate.name)
      let playlist = db.library.createPlaylist(account: account)
      playlist.managedObject.name = candidate.name
      playlist.updateAlphabeticSectionInitial(section: candidate.name)
      playlist.updateChangeDate()
      for song in items { playlist.createAndAppendPlaylistItem(for: song) }
      playlist.managedObject.duration = items.reduce(Int64(0)) { $0 + Int64($1.duration) }
      playlist.updateArtworkItems()
      created += 1
    }
    return "已合并收藏和播放记录，新建 \(created) 个歌单。未匹配 \(missing.count) 首歌曲、\(absentAlbums.count) 张专辑、\(absentArtists.count) 位艺人。跳过 \(skipped) 个缺少曲目的歌单。"
  }
}
