//
//  KugouLyricsProvider.swift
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

// MARK: - KugouLyricsProvider

struct KugouLyricsProvider: OnlineLyricsProvider {
  let source = OnlineLyricsSource.kugou

  struct SearchResponse: Decodable {
    struct Payload: Decodable {
      let info: [Song]?
    }

    struct TransParam: Decodable {
      let unionCover: String?

      enum CodingKeys: String, CodingKey {
        case unionCover = "union_cover"
      }
    }

    struct Song: Decodable {
      let hash: String?
      let albumAudioID: Int64?
      let albumID: String?
      let songname: String?
      let singername: String?
      let albumName: String?
      let duration: Int?
      let transParam: TransParam?

      enum CodingKeys: String, CodingKey {
        case hash
        case albumAudioID = "album_audio_id"
        case albumID = "album_id"
        case songname
        case singername
        case albumName = "album_name"
        case duration
        case transParam = "trans_param"
      }
    }

    let data: Payload?
  }

  private struct CredentialResponse: Decodable {
    struct Candidate: Decodable {
      let id: String?
      let accesskey: String?
      let song: String?
      let singer: String?
      /// Milliseconds.
      let duration: Int?
    }

    let candidates: [Candidate]?
  }

  private struct DownloadResponse: Decodable {
    let content: String?
    let fmt: String?
  }

  func search(_ query: OnlineLyricsQuery) async throws -> [OnlineLyricsCandidate] {
    let keyword = query.searchKeyword
    var songs = try await request(keyword: keyword)
    if songs.isEmpty, !query.artist.isEmpty {
      songs = try await request(keyword: query.title)
    }
    songs = Self.relevant(
      songs,
      tokens: keyword.split(whereSeparator: \.isWhitespace).map(String.init)
    )

    return songs.compactMap { song in
      guard let hash = song.hash, !hash.isEmpty,
            let name = song.songname, !name.isEmpty
      else { return nil }
      return OnlineLyricsCandidate(
        source: source,
        identifier: "\(hash)|\(song.albumAudioID ?? 0)",
        title: name,
        artist: song.singername ?? "",
        album: song.albumName ?? "",
        duration: max(0, song.duration ?? 0) * 1_000,
        inlineLyrics: nil,
        artworkURL: Self.artworkURL(from: song.transParam?.unionCover),
        albumIdentifier: song.albumID
      )
    }
  }

  func lyrics(for candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsPayload? {
    let parts = candidate.identifier.split(separator: "|", maxSplits: 1)
    guard let hash = parts.first.map(String.init) else { return nil }
    let albumAudioID = parts.count > 1 ? String(parts[1]) : ""

    var credentialItems = [
      URLQueryItem(name: "ver", value: "1"),
      URLQueryItem(name: "man", value: "yes"),
      URLQueryItem(name: "client", value: "mobi"),
      URLQueryItem(name: "hash", value: hash),
    ]
    if !albumAudioID.isEmpty, albumAudioID != "0" {
      credentialItems.append(URLQueryItem(name: "album_audio_id", value: albumAudioID))
    }
    guard let credentialURL = OnlineLyricsHTTP.url(
      base: "https://krcs.kugou.com/search",
      items: credentialItems
    ) else { return nil }

    let credentialData = try await OnlineLyricsHTTP.data(from: credentialURL)
    let credentials = try JSONDecoder().decode(CredentialResponse.self, from: credentialData)
    guard let best = Self.bestCandidate(credentials.candidates ?? [], for: candidate),
          let identifier = best.id, let accesskey = best.accesskey
    else { return nil }

    let downloadURL = OnlineLyricsHTTP.url(
      base: "https://lyrics.kugou.com/download",
      items: [
        URLQueryItem(name: "ver", value: "1"),
        URLQueryItem(name: "client", value: "pc"),
        URLQueryItem(name: "id", value: identifier),
        URLQueryItem(name: "accesskey", value: accesskey),
        URLQueryItem(name: "fmt", value: "krc"),
        URLQueryItem(name: "charset", value: "utf8"),
      ]
    )
    guard let downloadURL else { return nil }
    let downloadData = try await OnlineLyricsHTTP.data(from: downloadURL)
    let download = try JSONDecoder().decode(DownloadResponse.self, from: downloadData)
    guard let content = download.content,
          let decrypted = Self.decrypt(content, format: download.fmt)
    else { return nil }

    return OnlineLyricsPayload(
      text: decrypted,
      translation: nil,
      isWordTimed: KRCFileParser.isKRC(decrypted)
    )
  }

  private func request(keyword: String) async throws -> [SearchResponse.Song] {
    guard let url = OnlineLyricsHTTP.url(
      base: "https://mobiles.kugou.com/api/v3/search/song",
      items: [
        URLQueryItem(name: "format", value: "json"),
        URLQueryItem(name: "keyword", value: keyword),
        URLQueryItem(name: "page", value: "1"),
        URLQueryItem(name: "pagesize", value: "20"),
        URLQueryItem(name: "showtype", value: "1"),
      ]
    ) else { return [] }

    let data = try await OnlineLyricsHTTP.data(from: url)
    return try Self.decodeSearch(data)
  }

  static func decodeSearch(_ data: Data) throws -> [SearchResponse.Song] {
    let response = try JSONDecoder().decode(SearchResponse.self, from: data)
    return response.data?.info ?? []
  }

  /// Kugou answers an artist hit with that singer's whole catalogue, so keep
  /// only entries whose name covers the title tokens (and singer the rest).
  private static func relevant(
    _ songs: [SearchResponse.Song],
    tokens: [String]
  )
    -> [SearchResponse.Song] {
    let usable = tokens.filter { $0.count >= 2 }
    guard !usable.isEmpty else { return songs }
    let titleTokens = usable.filter { token in
      songs.contains { ($0.songname ?? "").localizedCaseInsensitiveContains(token) }
    }
    let artistTokens = usable.filter { token in
      !titleTokens.contains(token) && songs.contains {
        ($0.singername ?? "").localizedCaseInsensitiveContains(token)
      }
    }
    guard !titleTokens.isEmpty || !artistTokens.isEmpty else { return songs }
    let kept = songs.filter { song in
      let name = song.songname ?? ""
      let singer = song.singername ?? ""
      if !titleTokens.isEmpty {
        return titleTokens.allSatisfy { name.localizedCaseInsensitiveContains($0) }
      }
      return artistTokens.allSatisfy {
        singer.localizedCaseInsensitiveContains($0) || name.localizedCaseInsensitiveContains($0)
      }
    }
    return kept.isEmpty ? songs : kept
  }

  /// The search stage returns one song entry, the lyric stage may offer several
  /// candidates (studio / live / cover). Pick the one closest to the song entry.
  private static func bestCandidate(
    _ candidates: [CredentialResponse.Candidate],
    for target: OnlineLyricsCandidate
  )
    -> CredentialResponse.Candidate? {
    var best: (candidate: CredentialResponse.Candidate, score: Int)?
    for candidate in candidates {
      guard let name = candidate.song,
            let identity = OnlineLyricsRanker.identityScore(
              title: target.title, artist: target.artist,
              candidateTitle: name, candidateArtist: candidate.singer ?? ""
            ) else { continue }
      var score = identity
      if target.duration > 0, let duration = candidate.duration, duration > 0 {
        let delta = abs(duration - target.duration)
        guard delta <= LyricsRecording.durationTolerance(target.duration) else { continue }
        score += max(0, 10 - delta / 1_000)
      }
      if best == nil || score > best!.score {
        best = (candidate, score)
      }
    }
    return best?.candidate
  }

  /// Search results carry the cover template with a `{size}` placeholder.
  private static func artworkURL(from template: String?) -> URL? {
    guard let template, !template.isEmpty else { return nil }
    let sized = template.replacingOccurrences(of: "{size}", with: "400")
    let secure = sized.hasPrefix("http://") ? "https://" + sized.dropFirst(7) : sized
    return URL(string: secure)
  }

  private static func normalized(_ text: String) -> String {
    text.folding(
      options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
      locale: .current
    )
    .filter { !$0.isWhitespace }
  }

  private static func decrypt(_ content: String, format: String?) -> String? {
    guard let data = Data(base64Encoded: content) else { return nil }
    if data.starts(with: Data("krc1".utf8)) {
      return KRCFileParser.decrypt(data)
    }
    guard format != "krc", let plain = String(data: data, encoding: .utf8) else { return nil }
    return plain
  }
}
