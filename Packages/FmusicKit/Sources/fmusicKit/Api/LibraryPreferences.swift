import Foundation
import AVFoundation

public struct TrackFields: Codable, Sendable, Equatable {
  public let title: String
  public let artist: String
  public let album: String
  public let year: Int

  public init(title: String, artist: String, album: String, year: Int) {
    self.title = title
    self.artist = artist
    self.album = album
    self.year = year
  }
}

struct TrackEdit: Codable {
  let original: TrackFields
  let fields: TrackFields
  let albumID: String
  let albumArtist: String?
}

enum LibraryPreferences {
  static func key(_ account: AccountInfo, _ kind: String, _ id: String) -> String {
    "fmusic.\(account.serverHash).\(account.userHash).\(kind).\(id)"
  }

  static func edit(_ account: AccountInfo, _ id: String) -> TrackEdit? {
    guard let data = UserDefaults.standard.data(forKey: key(account, "edit", id)) else { return nil }
    return try? JSONDecoder().decode(TrackEdit.self, from: data)
  }

  static func cover(_ account: AccountInfo, _ id: String) -> String? {
    guard let path = UserDefaults.standard.string(forKey: key(account, "cover", id)),
          FileManager.default.fileExists(atPath: path) else { return nil }
    return path
  }
}

extension AbstractLibraryEntity {
  public var chosenCover: String? {
    guard let info = account?.info else { return nil }
    return LibraryPreferences.cover(info, id)
  }

  @MainActor public func chooseCover(_ data: Data?) throws {
    guard let info = account?.info else { throw CocoaError(.fileNoSuchFile) }
    let key = LibraryPreferences.key(info, "cover", id)
    let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                            appropriateFor: nil, create: true)
      .appendingPathComponent("fmusic/ChosenCovers")
    let url = folder.appendingPathComponent(FileSourceLibraryWriter.stableID(prefix: "art_", value: key))
    if let data {
      guard data.count <= 24 * 1024 * 1024, ArtworkImageEncoder.isDecodable(data)
      else { throw CocoaError(.fileReadCorruptFile) }
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try data.write(to: url, options: .atomic)
      UserDefaults.standard.set(url.path, forKey: key)
    } else {
      if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
      UserDefaults.standard.removeObject(forKey: key)
    }
    ArtworkImageLoader.clearCache()
    NotificationCenter.default.post(name: .librarySongsSynced, object: nil)
  }
}

extension Song {
  public var hasManualMetadata: Bool {
    guard let info = account?.info else { return false }
    return LibraryPreferences.edit(info, id) != nil
  }

  public var metadataSource: String {
    if hasManualMetadata { return "手动锁定" }
    guard let info = account?.info, let match = MetadataOverrideStore.scoped(info).confirmedOverride(for: id, existing: self),
          match.album == album?.name else { return "文件或歌词" }
    return match.source
  }
}

extension Song {
  /// Read the source again on demand. Only populate the form, never write tags to the source.
  @MainActor public func originalFields() async throws -> TrackFields {
    guard let path = url, let info = account?.info else { throw CocoaError(.fileNoSuchFile) }
    let kit = FmusicKit.shared
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .appendingPathExtension((path as NSString).pathExtension)
    defer { try? FileManager.default.removeItem(at: temp) }
    let file: URL
    if let relative = relFilePath,
       let cached = CacheFileManager.shared.getAbsolutefmusicPath(relFilePath: relative),
       FileManager.default.fileExists(atPath: cached.path) {
      file = cached
    } else if kit.settings.user.isOnlineMode,
              let login = kit.storage.settings.accounts.getSetting(info).read.loginCredentials,
              login.backendApi == .webdav, let base = URL(string: login.activeBackendServerUrl) {
      let entry = WebDAVEntry(relativePath: path, isDirectory: false, size: size,
                              lastModified: nil, contentType: contentType)
      let prefix = try await WebDAVClient(baseURL: base, credentials: login).metadataPrefix(for: entry)
      try prefix.write(to: temp)
      file = temp
    } else { throw CocoaError(.fileNoSuchFile) }
    let original = LibraryPreferences.edit(info, id)?.original
      ?? TrackFields(title: title, artist: artistDisplay ?? "", album: album?.name ?? "", year: year)
    return try await Self.sourceTags(file, fallback: original)
  }

  nonisolated static func sourceTags(_ url: URL, fallback: TrackFields) async throws -> TrackFields {
    let tags = await AudioTags.read(url, probeFormat: true)
    let (title, artist, album, year) = (tags.title, tags.artist, tags.album, tags.year)
    guard title != nil || artist != nil || album != nil || year != nil else { throw CocoaError(.fileReadCorruptFile) }
    return TrackFields(title: title ?? fallback.title, artist: artist.map { ArtistCredits($0).display } ?? fallback.artist,
                       album: album ?? fallback.album, year: year ?? fallback.year)
  }
}

/// Desktop, menu bar, sidebar and player share one calibration per source and recording.
@MainActor
public enum TrackLyricTiming {
  private static weak var lastTrack: AbstractPlayableMO?
  private static var cachedCorrection = 0

  static func value(account: AccountInfo, id: String, defaults: UserDefaults) -> Int {
    let key = LibraryPreferences.key(account, "lyricOffset", id)
    if defaults.object(forKey: key) == nil {
      let legacy = defaults.dictionary(forKey: "fmusic.desktopLyrics.songOffsets")?[id] as? Int ?? 0
      if legacy != 0 { defaults.set(legacy, forKey: key) }
    }
    return min(5000, max(-5000, defaults.integer(forKey: key)))
  }

  public static func correction(_ track: AbstractPlayable?) -> Int {
    guard let track else { return 0 }
    if lastTrack === track.playableManagedObject { return cachedCorrection }
    guard let info = track.account?.info else { return 0 }
    cachedCorrection = value(account: info, id: track.id, defaults: .standard)
    lastTrack = track.playableManagedObject
    return cachedCorrection
  }

  public static func set(_ milliseconds: Int, for track: AbstractPlayable) {
    guard let info = track.account?.info else { return }
    let key = LibraryPreferences.key(info, "lyricOffset", track.id)
    let clamped = min(5000, max(-5000, milliseconds))
    UserDefaults.standard.set(clamped, forKey: key)
    lastTrack = track.playableManagedObject
    cachedCorrection = clamped
    NotificationCenter.default.post(name: .lyricsOffsetChanged, object: nil)
  }
}
