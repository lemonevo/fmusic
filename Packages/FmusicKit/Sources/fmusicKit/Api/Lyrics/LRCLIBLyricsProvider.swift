//
//  LRCLIBLyricsProvider.swift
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

// MARK: - LRCLIBLyricsProvider

struct LRCLIBLyricsProvider: OnlineLyricsProvider {
  let source = OnlineLyricsSource.lrclib

  struct Record: Decodable {
    let id: Int
    let trackName: String?
    let artistName: String?
    let albumName: String?
    let duration: Double?
    let instrumental: Bool?
    let plainLyrics: String?
    let syncedLyrics: String?
  }

  func search(_ query: OnlineLyricsQuery) async throws -> [OnlineLyricsCandidate] {
    var items = [URLQueryItem(name: "track_name", value: query.title)]
    if !query.artist.isEmpty {
      items.append(URLQueryItem(name: "artist_name", value: query.artist))
    }
    var records = try await request(items: items)

    if records.isEmpty {
      let keyword = [query.title, query.artist]
        .filter { !$0.isEmpty }
        .joined(separator: " ")
      records = try await request(items: [URLQueryItem(name: "q", value: keyword)])
    }
    if records.isEmpty {
      records = try await request(items: [URLQueryItem(name: "q", value: query.title)])
    }

    return records.prefix(30).compactMap { record in
      guard record.instrumental != true,
            let title = record.trackName, !title.isEmpty
      else { return nil }
      let lyrics = [record.syncedLyrics, record.plainLyrics]
        .compactMap { $0 }
        .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
      guard let lyrics else { return nil }
      return OnlineLyricsCandidate(
        source: source,
        identifier: String(record.id),
        title: title,
        artist: record.artistName ?? "",
        album: record.albumName ?? "",
        duration: record.duration.map { Int(($0 * 1000).rounded()) } ?? 0,
        inlineLyrics: OnlineLyricsPayload(
          text: lyrics,
          translation: nil,
          isWordTimed: YRCFileParser.isYRC(lyrics)
        ),
        artworkURL: nil,
        albumIdentifier: nil
      )
    }
  }

  func lyrics(for candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsPayload? {
    candidate.inlineLyrics
  }

  private func request(items: [URLQueryItem]) async throws -> [Record] {
    guard let url = OnlineLyricsHTTP.url(base: "https://lrclib.net/api/search", items: items)
    else { return [] }
    let data = try await OnlineLyricsHTTP.data(from: url)
    return try Self.decodeSearch(data)
  }

  static func decodeSearch(_ data: Data) throws -> [Record] {
    return try JSONDecoder().decode([Record].self, from: data)
  }
}
