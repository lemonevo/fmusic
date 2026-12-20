//
//  ReleaseLookup.swift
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

enum ReleaseLookup {
  typealias Search = @Sendable (OnlineLyricsSource, OnlineLyricsQuery) async throws -> [OnlineLyricsCandidate]
  @TaskLocal static var lookup: Search = { try await search($0, $1) }

  static let order: [OnlineLyricsSource] = [.netease, .qqmusic, .kuwo, .musicBrainz]

  static func kuwo(_ data: Data) throws -> [OnlineLyricsCandidate] {
    // Kuwo's legacy search returns single-quoted JSON5.
    guard let root = try JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) as? [String: Any],
          let rows = root["abslist"] as? [[String: Any]] else { return [] }
    return rows.compactMap { row in
      func text(_ name: String) -> String {
        (row[name] as? String ?? "").replacingOccurrences(of: "&nbsp;", with: " ")
          .replacingOccurrences(of: "&amp;", with: "&").trimmingCharacters(in: .whitespacesAndNewlines)
      }
      let title = text("SONGNAME").isEmpty ? text("NAME") : text("SONGNAME")
      guard !title.isEmpty, !text("ARTIST").isEmpty, !text("MUSICRID").isEmpty else { return nil }
      let path = text("web_albumpic_short").split(separator: "/").dropFirst().joined(separator: "/")
      let image = path.isEmpty || path.contains("..") ? nil :
        URL(string: "https://img1.kuwo.cn/star/albumcover/500/" + path)
      return OnlineLyricsCandidate(source: .kuwo, identifier: text("MUSICRID"), title: title,
        artist: ArtistCredits(text("ARTIST")).names.joined(separator: ", "), album: text("ALBUM"),
        duration: min(86400, max(0, Int(text("DURATION")) ?? 0)) * 1000,
        inlineLyrics: nil, artworkURL: image, albumIdentifier: text("ALBUMID"))
    }
  }

  static func brainz(_ data: Data) throws -> [OnlineLyricsCandidate] {
    guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let rows = root["recordings"] as? [[String: Any]] else { return [] }
    var results = [OnlineLyricsCandidate]()
    for row in rows {
      guard let id = row["id"] as? String, let title = row["title"] as? String,
            let credits = row["artist-credit"] as? [[String: Any]],
            let releases = row["releases"] as? [[String: Any]] else { continue }
      let artist = credits.compactMap { $0["name"] as? String ?? ($0["artist"] as? [String: Any])?["name"] as? String }.joined(separator: ", ")
      guard !artist.isEmpty else { continue }
      for release in releases where release["status"] as? String == "Official" {
        guard let album = release["title"] as? String, let mbid = release["id"] as? String,
              UUID(uuidString: mbid) != nil else { continue }
        let image = URL(string: "https://coverartarchive.org/release/\(mbid)/front-500")
        results.append(OnlineLyricsCandidate(source: .musicBrainz, identifier: id + "/" + mbid,
          title: title, artist: artist, album: album, duration: max(0, row["length"] as? Int ?? 0),
          inlineLyrics: nil, artworkURL: image, albumIdentifier: mbid))
      }
    }
    return results
  }

  static func search(_ source: OnlineLyricsSource, _ query: OnlineLyricsQuery) async throws -> [OnlineLyricsCandidate] {
    switch source {
    case .netease: return try await NetEaseLyricsProvider().search(query)
    case .qqmusic:
      let provider = QQMusicLyricsProvider()
      let hits = try await provider.search(query).filter { OnlineLyricsRanker.score(candidate: $0, query: query) != nil }
      var items = [OnlineLyricsCandidate]()
      for hit in hits.prefix(3) {
        try Task.checkCancellation()
        if let item = try? await provider.detail(hit) { items.append(item) }
      }
      return items
    case .kuwo:
      guard let url = OnlineLyricsHTTP.url(base: "https://search.kuwo.cn/r.s", items: [
        "all": query.searchKeyword, "ft": "music", "client": "kt", "cluster": "0", "pn": "0", "rn": "12",
        "rformat": "json", "encoding": "utf8", "show_copyright_off": "1", "vipver": "1", "plat": "pc",
        "ver": "MUSIC_9.1.1.2_BCS2", "issubtitle": "1"
      ].map { URLQueryItem(name: $0.key, value: $0.value) }) else { return [] }
      return try kuwo(await OnlineLyricsHTTP.data(from: url))
    case .musicBrainz:
      return try await BrainzGate.shared.lookup(query)
    default: return []
    }
  }
}

private actor BrainzGate {
  static let shared = BrainzGate()
  private var next = ContinuousClock.now

  func lookup(_ query: OnlineLyricsQuery) async throws -> [OnlineLyricsCandidate] {
    func quoted(_ text: String) -> String {
      "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
    var term = "recording:" + quoted(query.title)
    if !query.artist.isEmpty { term += " AND artist:" + quoted(ArtistCredits(query.artist).names.first ?? query.artist) }
    guard let url = OnlineLyricsHTTP.url(base: "https://musicbrainz.org/ws/2/recording/", items: [
      .init(name: "query", value: term), .init(name: "fmt", value: "json"), .init(name: "limit", value: "10")
    ]) else { return [] }
    while next > .now { try await Task.sleep(until: next, clock: .continuous) }
    try Task.checkCancellation()
    next = .now + .milliseconds(1100)
    var request = URLRequest(url: url)
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    request.setValue("fmusic/\(version) (macOS music library)", forHTTPHeaderField: "User-Agent")
    return try ReleaseLookup.brainz(await OnlineLyricsHTTP.data(for: request))
  }
}
