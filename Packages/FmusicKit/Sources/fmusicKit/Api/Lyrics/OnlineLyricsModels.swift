//
//  OnlineLyricsModels.swift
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
//  Online lookup and candidate ranking are independently implemented after studying
//  LyricsX-Next (MPL-2.0); no source code is copied from that project.
//

import Foundation

// MARK: - OnlineLyricsError

public enum OnlineLyricsError: LocalizedError {
  case noMatch

  public var errorDescription: String? {
    switch self {
    case .noMatch: L10n.tr("No matching lyrics found online.")
    }
  }
}

// MARK: - OnlineLyricsSource

public enum OnlineLyricsSource: String, CaseIterable, Sendable {
  case lrclib
  case netease
  case qqmusic
  case kugou
  case kuwo, musicBrainz

  var priorityBonus: Int {
    switch self {
    case .lrclib: 3
    case .netease: 2
    case .qqmusic: 1
    case .kuwo, .musicBrainz, .kugou: 0
    }
  }

  public var displayName: String {
    switch self {
    case .lrclib: "LRCLIB"
    case .netease: L10n.tr("NetEase Music")
    case .qqmusic: L10n.tr("QQ Music")
    case .kuwo: "酷我音乐"
    case .musicBrainz: "MusicBrainz"
    case .kugou: L10n.tr("Kugou Music")
    }
  }
}

// MARK: - OnlineLyricsQuery

struct OnlineLyricsQuery: Sendable, Equatable {
  let title: String
  let artist: String
  let album: String
  /// Milliseconds, 0 when unknown.
  let duration: Int

  var searchKeyword: String {
    var strippedArtist = artist
    for pattern in ["\\([^)]*\\)", "（[^）]*）", "\\[[^\\]]*\\]", "【[^】]*】"] {
      strippedArtist = strippedArtist.replacingOccurrences(
        of: pattern,
        with: " ",
        options: .regularExpression
      )
    }
    let cleanArtist = strippedArtist
      .replacingOccurrences(of: "[,，/&;；、+]+", with: " ", options: .regularExpression)
      .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return [title, cleanArtist]
      .filter { !$0.isEmpty }
      .joined(separator: " ")
  }
}

// MARK: - OnlineLyricsPayload

struct OnlineLyricsPayload: Sendable {
  let text: String
  let translation: String?
  let isWordTimed: Bool
}

// MARK: - OnlineLyricsCandidate

struct OnlineLyricsCandidate: Sendable {
  let source: OnlineLyricsSource
  let identifier: String
  let title: String
  let artist: String
  let album: String
  /// Milliseconds, 0 when unknown.
  let duration: Int
  /// Present when the search response already carried the lyrics.
  let inlineLyrics: OnlineLyricsPayload?
  /// Direct cover URL from the search response, when the provider supplies one.
  let artworkURL: URL?
  /// Provider-specific album id used to resolve the cover on demand.
  let albumIdentifier: String?
}

// MARK: - ScoredCandidate

struct ScoredCandidate: Sendable {
  let candidate: OnlineLyricsCandidate
  let score: Int
  var identityScore: Int { score - candidate.source.priorityBonus }

  func permitsArtwork(expectedAlbum: String, manual: Bool) -> Bool {
    guard candidate.source != .lrclib, identityScore >= 75 else { return false }
    return manual || expectedAlbum.isEmpty || OnlineLyricsRanker.sameRelease(candidate.album, expectedAlbum)
  }

  static func ambiguousRelease(_ entries: [Self]) -> Bool {
    let pool = entries.filter { !OnlineLyricsRanker.albumKey($0.candidate.album).isEmpty }
    guard let best = pool.map(\.identityScore).max() else { return false }
    let contenders = pool.filter { $0.identityScore >= best - 2 }
    return Set(contenders.map { OnlineLyricsRanker.albumKey($0.candidate.album) }).count > 1
  }

  // Count providers, not rows. A provider can return many copies of one release.
  static func consensusRelease(_ entries: [Self]) -> String? {
    guard let best = entries.map(\.identityScore).max() else { return nil }
    var votes = [OnlineLyricsSource: Set<String>]()
    for entry in entries where entry.identityScore >= max(75, best - 2) {
      let key = OnlineLyricsRanker.albumKey(entry.candidate.album)
      if !key.isEmpty { votes[entry.candidate.source, default: []].insert(key) }
    }
    let unique = votes.values.compactMap { $0.count == 1 ? $0.first : nil }
    return unique.first { key in unique.filter { $0 == key }.count > votes.count / 2 && votes.count >= 2 }
  }

  // A recording can appear on multiple releases. For an isolated track only,
  // rank artwork independently without assigning a guessed album to the song.
  static func recordingCovers(_ entries: [Self], query: OnlineLyricsQuery) -> [Self] {
    guard query.duration > 0, !query.artist.isEmpty, query.album.isEmpty else { return [] }
    var sources = [String: Set<OnlineLyricsSource>]()
    let close = entries.filter { entry in
      let item = entry.candidate
      guard entry.identityScore >= 93, item.duration > 0, abs(item.duration - query.duration) <= 2000,
            !LibraryHealth.unknown(item.album, artist: false),
            LyricsRecording.versions(item.album).isSubset(of: LyricsRecording.versions(query.title)) else { return false }
      sources[OnlineLyricsRanker.albumKey(item.album), default: []].insert(item.source)
      return item.source != .lrclib
    }
    func priority(_ entry: Self) -> Int {
      let item = entry.candidate
      let votes = sources[OnlineLyricsRanker.albumKey(item.album)]?.count ?? 0
      let title = OnlineLyricsRanker.sameRelease(item.album, query.title) ? 1 : 0
      return votes * 10000 + title * 3000 - abs(item.duration - query.duration)
    }
    return close.sorted { priority($0) > priority($1) }
  }

  static func preferredRelease(_ hits: [Self], query: OnlineLyricsQuery) -> String? {
    let close = hits.filter { $0.identityScore >= 93 && query.duration > 0 &&
      $0.candidate.duration > 0 && abs($0.candidate.duration - query.duration) <= 2000 &&
      LyricsRecording.versions($0.candidate.album).isSubset(of: LyricsRecording.versions(query.title)) }
    let key = OnlineLyricsRanker.albumKey
    let title = key(query.title)
    if close.contains(where: { $0.candidate.source != .lrclib && key($0.candidate.album) == title }) {
      return title
    }
    // Soundtrack titles frequently include the film between quotes or underscores.
    if let range = query.title.range(of: #"(?i)\bfrom\s+.+?\s+soundtrack"#, options: .regularExpression) {
      let film = key(String(query.title[range].dropFirst(4).dropLast(10)))
      let soundtracks = Set(close.map { key($0.candidate.album) }.filter {
        film.count >= 4 && $0.hasPrefix(film) && $0.contains("soundtrack")
      })
      if soundtracks.count == 1 { return soundtracks.first }
    }
    // A small difference in silence at either end is acceptable only when
    // another provider independently names this release for the closer cut.
    let corroborated = Set(hits.filter { hit in
      let item = hit.candidate
      return item.source == .qqmusic && item.artworkURL != nil && hit.identityScore >= 91 &&
        item.duration > 0 && abs(item.duration - query.duration) <= 4000 &&
        LyricsRecording.versions(item.album).isSubset(of: LyricsRecording.versions(query.title)) &&
        close.contains { $0.candidate.source != .qqmusic && key($0.candidate.album) == key(item.album) }
    }.map { key($0.candidate.album) })
    if corroborated.count == 1 { return corroborated.first }
    let official = Set(close.filter { $0.candidate.source == .qqmusic && $0.candidate.artworkURL != nil }
      .map { key($0.candidate.album) })
    if official.count == 1, let release = official.first,
       close.contains(where: { $0.candidate.source != .qqmusic && key($0.candidate.album) == release }) ||
       close.allSatisfy({ $0.candidate.source == .lrclib || key($0.candidate.album) == release }) {
      return release
    }
    return nil
  }

  static func automaticPool(_ scored: [Self]) -> [Self] {
    guard let best = scored.map(\.identityScore).max() else { return [] }
    // A format bonus must never rescue a weaker recording.
    return scored.filter { $0.identityScore >= max(75, best - 3) }
  }
}

// MARK: - OnlineLyricsSearchResult

/// One row of the manual lyrics search. The provider candidate stays private: the
/// lyrics text is fetched on demand through `OnlineLyricsService.preview(_:)`.
public struct OnlineLyricsSearchResult: Sendable, Identifiable {
  public let id: String
  public let title: String
  public let artist: String
  public let album: String
  /// Milliseconds, 0 when unknown.
  public let duration: Int
  public let source: OnlineLyricsSource
  public var sourceName: String { source.displayName }
  let candidate: OnlineLyricsCandidate
}

// MARK: - OnlineLyricsFormat

/// Native suffix of the fetched lyric file. Word timed formats drive the
/// karaoke-style effects; LRC is line timed only.
public enum OnlineLyricsFormat: String, Sendable, CaseIterable {
  case yrc = "YRC"
  case qrc = "QRC"
  case krc = "KRC"
  case lrc = "LRC"
  case txt = "TXT"

  public var isWordTimed: Bool {
    switch self {
    case .krc, .qrc, .yrc: true
    case .lrc, .txt: false
    }
  }
}

// MARK: - OnlineLyricsMatch

/// A ready-to-apply lyrics file plus the lines shown in the preview.
public struct OnlineLyricsMatch: Sendable {
  public struct Line: Sendable {
    public let text: String
    public let isTranslation: Bool
    public let startMilliseconds: Int?
  }

  /// Tab separated cache format, including translations and YRC word tokens.
  public let text: String
  public let lines: [Line]
  public let isWordTimed: Bool
  public let hasTranslation: Bool
  public let lineCount: Int
  public let format: OnlineLyricsFormat
}

// MARK: - OnlineMetadataMatch

/// Album & artist metadata from a provider that already passed the lyrics identity
/// checks. Used to fill unknown/unmerged metadata or when the user explicitly
/// requests a metadata re-match.
public struct OnlineMetadataMatch: Sendable {
  public let album: String
  public let artist: String
  public let source: OnlineLyricsSource
  public let score: Int
  public let artworkURL: URL?
  public let artworkURLs: [URL]
}
