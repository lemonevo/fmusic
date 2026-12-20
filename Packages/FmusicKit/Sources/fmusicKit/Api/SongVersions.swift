import CoreData
import Foundation

/// Suggestions only. Two different paths are never proof of an identical recording.
public struct SongVersion: Sendable {
  public let objectID: NSManagedObjectID
  public let id: String
  public let title: String
  public let artist: String
  public let album: String
  public let path: String
  public let duration: Int
  public let bitrate: Int
  public let size: Int
  public let favorite: Bool
  public let plays: Int
  public let lastPlayed: Date?
  public let offline: Bool
  public let format: String

  init(_ song: Song) {
    objectID = song.objectID
    id = song.id
    title = song.playableManagedObject.title ?? ""
    artist = song.artistDisplay ?? ""
    album = song.album?.managedObject.name ?? ""
    path = song.url ?? ""
    duration = song.duration > 0 ? song.duration : song.remoteDuration
    bitrate = song.bitrate
    size = song.size
    favorite = song.isFavorite
    plays = song.playCount
    lastPlayed = song.lastTimePlayed
    offline = song.isSavedOffline
    format = (path as NSString).pathExtension.uppercased()
  }

  private var lossless: Bool { ["FLAC", "WAV", "AIFF", "AIF", "ALAC"].contains(format) }

  static func preferred(_ lhs: Self, _ rhs: Self) -> Bool {
    if lhs.lossless != rhs.lossless { return lhs.lossless }
    if lhs.bitrate != rhs.bitrate { return lhs.bitrate > rhs.bitrate }
    if lhs.offline != rhs.offline { return lhs.offline }
    return lhs.id < rhs.id
  }
}

public struct SongVersionGroup: Sendable {
  public let versions: [SongVersion]
  public let key: String
  public let account: AccountInfo
  public var plays: Int { versions.reduce(0) { $0 + $1.plays } }
  public var favorite: Bool { versions.contains(where: \.favorite) }
  public var lastPlayed: Date? { versions.compactMap(\.lastPlayed).max() }

  private static func normalized(_ value: String) -> String {
    value.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
      .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
  }

  private struct Recording: Hashable {
    let title: String
    let artist: String
    let labels: Set<Int>
    var qualifiers = Set<String>()
  }

  static func find(_ songs: [Song], account: AccountInfo) -> [Self] {
    var buckets = [Recording: [SongVersion]]()
    for song in songs where song.account?.info == account {
      let item = SongVersion(song)
      let title = normalized(item.title)
      let artist = normalized(item.artist)
      guard !item.id.isEmpty, !item.path.isEmpty, item.duration > 0,
            !["", "unknown title", "未知标题"].contains(title),
            !["", "unknown artist", "未知艺人", "未知艺术家", "various artists", "群星"].contains(artist)
      else { continue }
      buckets[Recording(title: title, artist: artist, labels: []), default: []].append(item)
    }
    // A tag can omit "Live" or "Remastered" even though the filename identifies the version.
    var classified = [Recording: [SongVersion]]()
    for (recording, entries) in buckets where entries.count > 1 {
      for item in entries {
        let file = ((item.path as NSString).lastPathComponent as NSString).deletingPathExtension
        let labels = LyricsRecording.versions(file).union(LyricsRecording.versions(item.album))
        let qualifiers = LyricsRecording.qualifiers(file).union(LyricsRecording.qualifiers(item.album))
        let key = Recording(title: recording.title, artist: recording.artist, labels: labels, qualifiers: qualifiers)
        classified[key, default: []].append(item)
      }
    }
    var groups = [Self]()
    for (recording, entries) in classified where entries.count > 1 {
      let ordered = entries.sorted { $0.duration == $1.duration ? $0.id < $1.id : $0.duration < $1.duration }
      var start = 0
      while start < ordered.count {
        var end = start + 1
        while end < ordered.count, ordered[end].duration - ordered[start].duration <= 2 { end += 1 }
        let subset = ordered[start..<end]
        start = end
        guard subset.count > 1, Set(subset.map(\.id)).count == subset.count,
              Set(subset.map { Data($0.path.utf8) }).count == subset.count else { continue }
        let versions = subset.sorted(by: SongVersion.preferred)
        let components = [recording.title, recording.artist] + versions.map(\.id).sorted()
        let fingerprint = components.map { "\($0.utf8.count):\($0)" }.joined()
        groups.append(Self(versions: versions,
                           key: FileSourceLibraryWriter.stableID(prefix: "versions_", value: fingerprint),
                           account: account))
      }
    }
    return groups.sorted {
      let result = $0.versions[0].title.localizedStandardCompare($1.versions[0].title)
      return result == .orderedSame ? $0.key < $1.key : result == .orderedAscending
    }
  }

  struct Decision: Codable {
    let members: [String]
    let preferred: String?
  }

  private static func storageKey(_ account: AccountInfo) -> String {
    LibraryPreferences.key(account, "versions", "decisions")
  }

  static func decisions(_ account: AccountInfo) -> [String: Decision] {
    guard let data = UserDefaults.standard.data(forKey: storageKey(account)) else { return [:] }
    return (try? JSONDecoder().decode([String: Decision].self, from: data)) ?? [:]
  }

  public struct Selection: Sendable {
    private let values: [String: Decision]
    public init(for account: AccountInfo) { values = SongVersionGroup.decisions(account) }
    public func isIgnored(_ group: SongVersionGroup) -> Bool {
      guard let value = values[group.key] else { return false }
      return value.preferred == nil
    }
    public func preferredID(_ group: SongVersionGroup) -> String? { values[group.key]?.preferred }
  }

  public var preferredID: String? { Self.decisions(account)[key]?.preferred }
  public var ignored: Bool {
    guard let decision = Self.decisions(account)[key] else { return false }
    return decision.preferred == nil
  }

  @MainActor public func choose(_ preferred: String?, ignore: Bool = false) {
    var all = Self.decisions(account)
    if let preferred, !versions.contains(where: { $0.id == preferred }) { return }
    all[key] = preferred != nil || ignore ? Decision(members: versions.map(\.id), preferred: preferred) : nil
    guard let data = try? JSONEncoder().encode(all) else { return }
    UserDefaults.standard.set(data, forKey: Self.storageKey(account))
  }
}
