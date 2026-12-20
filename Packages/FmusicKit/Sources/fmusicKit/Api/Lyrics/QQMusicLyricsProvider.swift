//
//  QQMusicLyricsProvider.swift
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

// MARK: - QQMusicLyricsProvider

struct QQMusicLyricsProvider: OnlineLyricsProvider {
  let source = OnlineLyricsSource.qqmusic

  private static let referer = "https://y.qq.com/"
  private static let browserUserAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

  struct SmartboxResponse: Decodable {
    struct Payload: Decodable {
      let song: Songs?
    }

    struct Songs: Decodable {
      let itemlist: [Item]?
    }

    struct Item: Decodable {
      let id: String?
      let mid: String?
      let name: String?
      let singer: String?
    }

    let code: Int?
    let data: Payload?
  }

  func search(_ query: OnlineLyricsQuery) async throws -> [OnlineLyricsCandidate] {
    let keyword = query.searchKeyword
    var items = try await request(keyword: keyword)
    if items.isEmpty, !query.artist.isEmpty {
      items = try await request(keyword: query.title)
    }

    return items.compactMap { item in
      guard let identifier = item.id, !identifier.isEmpty,
            let name = item.name, !name.isEmpty
      else { return nil }
      // Carry the public song mid so album metadata can be fetched on demand.
      let lookup = [identifier, item.mid ?? ""].joined(separator: "|")
      return OnlineLyricsCandidate(
        source: source,
        identifier: lookup,
        title: name,
        artist: item.singer ?? "",
        album: "",
        duration: 0,
        inlineLyrics: nil,
        artworkURL: nil,
        albumIdentifier: nil
      )
    }
  }

  private struct SingleSongResponse: Decodable {
    struct Item: Decodable {
      struct Album: Decodable {
        let name: String?
        let mid: String?
      }

      struct Singer: Decodable { let name: String? }
      let album: Album?
      let interval: Int?
      let title: String?
      let name: String?
      let singer: [Singer]?
      let mid: String?
    }

    let data: [Item]?
  }

  func detail(_ candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsCandidate? {
    let parts = candidate.identifier.split(
      separator: "|",
      maxSplits: 1,
      omittingEmptySubsequences: false
    )
    guard parts.count == 2 else { return nil }
    let mid = String(parts[1])
    guard !mid.isEmpty,
          let url = OnlineLyricsHTTP.url(
            base: "https://c.y.qq.com/v8/fcg-bin/fcg_play_single_song.fcg",
            items: [
              URLQueryItem(name: "songmid", value: mid),
              URLQueryItem(name: "format", value: "json"),
              URLQueryItem(name: "platform", value: "yqq"),
              URLQueryItem(name: "needNewCode", value: "0"),
            ]
          )
    else { return nil }
    let data = try await OnlineLyricsHTTP.data(from: url, referer: Self.referer)
    let response = try JSONDecoder().decode(SingleSongResponse.self, from: data)
    guard let item = response.data?.first(where: { $0.mid == mid }),
          let album = item.album?.name, !album.isEmpty,
          let seconds = item.interval, (1...86400).contains(seconds),
          let title = item.name ?? item.title, !title.isEmpty else { return nil }
    let artist = item.singer?.compactMap(\.name).joined(separator: ", ") ?? ""
    guard !artist.isEmpty else { return nil }
    let image = item.album?.mid.flatMap { id -> URL? in
      guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
      return URL(string: "https://y.gtimg.cn/music/photo_new/T002R500x500M000\(id).jpg")
    }
    return OnlineLyricsCandidate(source: source, identifier: candidate.identifier, title: title,
      artist: artist, album: album, duration: seconds * 1000, inlineLyrics: nil,
      artworkURL: image, albumIdentifier: item.album?.mid)
  }

  func lyrics(for candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsPayload? {
    guard let rawID = candidate.identifier.split(separator: "|").first,
          let songID = Int64(rawID),
          let url = URL(string: "https://c.y.qq.com/qqmusic/fcgi-bin/lyric_download.fcg")
    else { return nil }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue(Self.referer, forHTTPHeaderField: "Referer")
    request.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
    request.httpBody = Data("musicid=\(songID)&version=15&miniversion=82&lrctype=4".utf8)

    let data = try await OnlineLyricsHTTP.data(for: request)
    guard var xml = String(data: data, encoding: .utf8) else { return nil }
    xml = xml
      .replacingOccurrences(of: "<!--", with: "")
      .replacingOccurrences(of: "-->", with: "")

    guard let raw = Self.cdata("content", in: xml) else { return nil }
    let compact = raw.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
    let decoded: String
    if Self.isHex(compact) {
      guard let decrypted = decryptQQMusicQrc(compact) else { return nil }
      decoded = decrypted
    } else {
      decoded = raw
    }
    guard let text = Self.qrcText(from: decoded) else { return nil }

    let translation = Self.cdata("contentts", in: xml).flatMap { value in
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : Self.unescaped(value)
    }
    return OnlineLyricsPayload(
      text: text,
      translation: translation,
      isWordTimed: QRCFileParser.isQRC(text)
    )
  }

  private func request(keyword: String) async throws -> [SmartboxResponse.Item] {
    guard let url = OnlineLyricsHTTP.url(
      base: "https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg",
      items: [URLQueryItem(name: "key", value: keyword)]
    ) else { return [] }

    let data = try await OnlineLyricsHTTP.data(from: url, referer: Self.referer)
    return try Self.decodeSearch(data)
  }

  static func decodeSearch(_ data: Data) throws -> [SmartboxResponse.Item] {
    let response = try JSONDecoder().decode(SmartboxResponse.self, from: data)
    if let code = response.code, code != 0 { return [] }
    return response.data?.song?.itemlist ?? []
  }

  private static func cdata(_ tag: String, in xml: String) -> String? {
    let pattern = "<\(tag)(?:\\s[^>]*)?><!\\[CDATA\\[(.*?)\\]\\]></\(tag)>"
    guard let regex = try? NSRegularExpression(
      pattern: pattern,
      options: [.dotMatchesLineSeparators]
    ) else { return nil }
    let range = NSRange(xml.startIndex..., in: xml)
    guard let match = regex.firstMatch(in: xml, range: range),
          let contentRange = Range(match.range(at: 1), in: xml)
    else { return nil }
    return String(xml[contentRange])
  }

  private static func isHex(_ text: String) -> Bool {
    guard !text.isEmpty, text.count % 2 == 0 else { return false }
    return text.allSatisfy { $0.isASCII && $0.isHexDigit }
  }

  /// The decrypted payload is a nested QrcInfos XML whose LyricContent attribute
  /// carries the actual lyric text; native QRC parsing happens in
  /// `LyricsTextParser`.
  private static func qrcText(from decoded: String) -> String? {
    var text = decoded
    if let marker = text.range(of: "LyricContent=\""),
       let end = text[marker.upperBound...].lastIndex(of: "\"") {
      text = String(text[marker.upperBound ..< end])
    }
    text = unescaped(text)
    return text.isEmpty ? nil : text
  }

  private static func unescaped(_ text: String) -> String {
    text
      .replacingOccurrences(of: "&#10;", with: "\n")
      .replacingOccurrences(of: "&#13;", with: "\r")
      .replacingOccurrences(of: "&#32;", with: " ")
      .replacingOccurrences(of: "&#39;", with: "'")
      .replacingOccurrences(of: "&#40;", with: "(")
      .replacingOccurrences(of: "&#41;", with: ")")
      .replacingOccurrences(of: "&#45;", with: "-")
      .replacingOccurrences(of: "&#46;", with: ".")
      .replacingOccurrences(of: "&#58;", with: ":")
      .replacingOccurrences(of: "&#64;", with: "@")
      .replacingOccurrences(of: "&#95;", with: "_")
      .replacingOccurrences(of: "&#124;", with: "|")
      .replacingOccurrences(of: "&quot;", with: "\"")
      .replacingOccurrences(of: "&apos;", with: "'")
      .replacingOccurrences(of: "&lt;", with: "<")
      .replacingOccurrences(of: "&gt;", with: ">")
      .replacingOccurrences(of: "&amp;", with: "&")
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
  }
}
