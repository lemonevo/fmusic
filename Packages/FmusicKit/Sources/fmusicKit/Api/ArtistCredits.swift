import CoreData
import Foundation

struct ArtistCredits {
  static let indivisible = ["AC/DC", "Simon & Garfunkel", "Tyler, The Creator", "Earth, Wind & Fire",
                            "Guns N' Roses", "Crosby, Stills & Nash", "Florence + The Machine"]
  private static let tokens: NSRegularExpression = {
    let names = indivisible.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
    return try! NSRegularExpression(pattern: "(?i)(?<![\\p{L}\\p{N}])(" + names +
      #")(?![\p{L}\p{N}])|[,，、;；/&＆]|\s+(?:feat(?:uring)?|ft)\.?\s+"#)
  }()

  let display: String
  let names: [String]
  init(_ raw: String) {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let fields = text.split(separator: "\0").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    var parts = fields
    if fields.count == 1, let value = fields.first {
      // One tag may contain a list. Explicit multi-value credits are already atomic.
      let source = value as NSString
      var start = 0
      parts = []
      for match in Self.tokens.matches(in: value, range: NSRange(location: 0, length: source.length))
        where match.range(at: 1).location == NSNotFound {
        parts.append(source.substring(with: NSRange(location: start, length: match.range.location - start)))
        start = NSMaxRange(match.range)
      }
      parts.append(source.substring(from: start))
    }
    var seen = Set<String>()
    let cleaned = parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty && seen.insert($0.precomposedStringWithCanonicalMapping.lowercased()).inserted }
    names = cleaned.isEmpty ? ["Unknown Artist"] : cleaned
    display = fields.count == 1 && !cleaned.isEmpty && cleaned.count == parts.count ? fields[0] : names.joined(separator: ", ")
  }

  func assign(to song: Song, resolve: (String) -> Artist) {
    let artists = names.map(resolve)
    let ordered = NSOrderedSet(array: artists.map(\.managedObject))
    if song.managedObject.performers != ordered { song.managedObject.performers = ordered }
    if song.managedObject.artistDisplay != display { song.managedObject.artistDisplay = display }
    song.artist = artists.first
  }

  static func rebuild(account: Account, library: LibraryStorage) {
    var byName = [String: Artist]()
    let original = library.getArtists(for: account)
    for artist in original { byName[artist.name.lowercased()] = artist }
    func resolve(_ name: String, scope: String) -> Artist {
      let key = name.lowercased()
      if let artist = byName[key] { return artist }
      let artist = library.createArtist(account: account)
      artist.id = FileSourceLibraryWriter.stableID(prefix: "\(scope)_artist_", value: key)
      artist.name = name
      artist.remoteStatus = .available
      byName[key] = artist
      return artist
    }
    for song in library.getSongs(for: account) where song.managedObject.performers?.count ?? 0 == 0 {
      guard let raw = song.artistDisplay else { continue }
      let scope = song.id.hasPrefix("webdav") ? "webdav" : (song.id.hasPrefix("opened") ? "opened" : "local")
      let old = song.artist
      ArtistCredits(raw).assign(to: song) { resolve($0, scope: scope) }
      if let old, old.isFavorite {
        for artist in song.performers where !artist.isFavorite {
          artist.isFavorite = true
          artist.starredDate = old.starredDate
        }
      }
    }
    for old in original where old.managedObject.creditedSongs?.isEmpty != false &&
      old.managedObject.songs?.count ?? 0 == 0 {
      let credits = ArtistCredits(old.name)
      guard credits.names.count > 1 else { continue }
      let lead = resolve(credits.names[0], scope: old.id.hasPrefix("webdav") ? "webdav" : "local")
      for album in old.albums { album.artist = lead }
      if lead.artwork == nil { lead.artwork = old.artwork }
      library.deleteArtist(artist: old)
    }
  }
}
