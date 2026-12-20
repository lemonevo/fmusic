//
//  NetEaseLyricsProvider.swift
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
import os.log
import CommonCrypto
import CryptoKit

// MARK: - NetEaseLyricsProvider

struct NetEaseLyricsProvider: OnlineLyricsProvider {
  let source = OnlineLyricsSource.netease

  private static let referer = "https://music.163.com/"
  private static let browserUserAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

  struct SearchResponse: Decodable {
    struct Result: Decodable {
      let songs: [Song]?
    }

    struct Song: Decodable {
      struct Artist: Decodable {
        let name: String?
      }

      struct Album: Decodable {
        let id: Int64?
        let name: String?
      }

      let id: Int64
      let name: String?
      let duration: Int64?
      let artists: [Artist]?
      let album: Album?
    }

    let result: Result?
  }

  private struct LegacyLyricsResponse: Decodable {
    struct Payload: Decodable {
      let lyric: String?
    }

    let lrc: Payload?
    let tlyric: Payload?
    let nolyric: Bool?
  }

  private struct EapiLyricsResponse: Decodable {
    struct Payload: Decodable {
      let lyric: String?
    }

    let lrc: Payload?
    let tlyric: Payload?
    let yrc: Payload?
    let ytlrc: Payload?
  }

  private struct AlbumDetailResponse: Decodable {
    struct Album: Decodable {
      let picUrl: String?
    }

    let album: Album?
  }

  func artworkURL(for candidate: OnlineLyricsCandidate) async -> URL? {
    guard let albumID = candidate.albumIdentifier, !albumID.isEmpty,
          let url = URL(string: "https://music.163.com/api/album/\(albumID)")
    else { return nil }
    guard let data = try? await OnlineLyricsHTTP.data(from: url, referer: Self.referer),
          let response = try? JSONDecoder().decode(AlbumDetailResponse.self, from: data),
          let raw = response.album?.picUrl
    else { return nil }
    let secure = raw.hasPrefix("http://") ? "https://" + raw.dropFirst(7) : raw
    return URL(string: secure)
  }

  func search(_ query: OnlineLyricsQuery) async throws -> [OnlineLyricsCandidate] {
    let keyword = query.searchKeyword
    var songs = try await request(keyword: keyword)
    if songs.isEmpty, !query.artist.isEmpty {
      songs = try await request(keyword: query.title)
    }
    os_log(
      "NetEase search %{public}@ -> %d",
      log: onlineLyricsLog,
      type: .info,
      keyword,
      songs.count
    )
    for song in songs.prefix(3) {
      os_log(
        "  candidate %lld %{public}@/%{public}@ %lld",
        log: onlineLyricsLog,
        type: .info,
        song.id,
        song.name ?? "",
        (song.artists ?? []).compactMap(\.name).joined(separator: ","),
        song.duration ?? 0
      )
    }

    return songs.compactMap { song in
      guard let title = song.name, !title.isEmpty else { return nil }
      let artists = (song.artists ?? [])
        .compactMap(\.name)
        .filter { !$0.isEmpty }
        .joined(separator: ", ")
      return OnlineLyricsCandidate(
        source: source,
        identifier: String(song.id),
        title: title,
        artist: artists,
        album: song.album?.name ?? "",
        duration: Int(song.duration ?? 0),
        inlineLyrics: nil,
        artworkURL: nil,
        albumIdentifier: song.album?.id.map(String.init)
      )
    }
  }

  private func request(keyword: String) async throws -> [SearchResponse.Song] {
    let items = [
      URLQueryItem(name: "csrf_token", value: ""),
      URLQueryItem(name: "s", value: keyword),
      URLQueryItem(name: "type", value: "1"),
      URLQueryItem(name: "offset", value: "0"),
      URLQueryItem(name: "limit", value: "20"),
      URLQueryItem(name: "total", value: "true"),
    ]
    guard let url = OnlineLyricsHTTP.url(
      base: "https://music.163.com/api/search/get/web",
      items: items
    ) else { return [] }

    let data = try await OnlineLyricsHTTP.data(from: url, referer: Self.referer)
    return try Self.decodeSearch(data)
  }

  static func decodeSearch(_ data: Data) throws -> [SearchResponse.Song] {
    let response = try JSONDecoder().decode(SearchResponse.self, from: data)
    return response.result?.songs ?? []
  }

  func lyrics(for candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsPayload? {
    guard let songID = Int64(candidate.identifier) else { return nil }
    do {
      if let payload = try await eapiLyrics(songID: songID) {
        os_log(
          "NetEase eapi %lld -> word=%d text=%d translation=%d",
          log: onlineLyricsLog,
          type: .info,
          songID,
          payload.isWordTimed ? 1 : 0,
          payload.text.count,
          payload.translation?.count ?? 0
        )
        return payload
      }
      os_log("NetEase eapi %lld -> empty", log: onlineLyricsLog, type: .info, songID)
    } catch {
      os_log(
        "NetEase eapi %lld failed: %{public}@",
        log: onlineLyricsLog,
        type: .error,
        songID,
        error.localizedDescription
      )
    }
    return try await legacyLyrics(songID: songID)
  }

  private func eapiLyrics(songID: Int64) async throws -> OnlineLyricsPayload? {
    guard let params = NetEaseEAPI.params(songID: songID),
          let url = URL(string: "https://interface3.music.163.com/eapi/song/lyric/v1")
    else { return nil }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue(Self.referer, forHTTPHeaderField: "Referer")
    request.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
    // The eapi endpoint rejects requests without an Android client marker.
    request.setValue("os=android; appver=8.0.0", forHTTPHeaderField: "Cookie")
    request.httpBody = Data("params=\(params)".utf8)

    let data = try await OnlineLyricsHTTP.data(for: request)
    let response = try JSONDecoder().decode(EapiLyricsResponse.self, from: data)
    os_log(
      "NetEase eapi payload %lld yrc=%d lrc=%d tlyric=%d",
      log: onlineLyricsLog,
      type: .info,
      songID,
      response.yrc?.lyric?.count ?? 0,
      response.lrc?.lyric?.count ?? 0,
      response.tlyric?.lyric?.count ?? 0
    )
    guard let original = Self.bestOriginalText(from: response) else { return nil }

    let translation = [response.ytlrc?.lyric, response.tlyric?.lyric]
      .compactMap { $0 }
      .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    return OnlineLyricsPayload(
      text: original,
      translation: translation,
      isWordTimed: YRCFileParser.isYRC(original)
    )
  }

  private static func bestOriginalText(from response: EapiLyricsResponse) -> String? {
    if let yrc = response.yrc?.lyric, YRCFileParser.isYRC(yrc) {
      return yrc
    }
    if let lrc = response.lrc?.lyric {
      let cleaned = sanitizedEapiLRC(lrc)
      if !cleaned.isEmpty { return cleaned }
    }
    return nil
  }

  /// The eapi `lrc` field mixes JSON credit rows with the timed lines.
  private static func sanitizedEapiLRC(_ text: String) -> String {
    text.components(separatedBy: .newlines)
      .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("{") }
      .joined(separator: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func legacyLyrics(songID: Int64) async throws -> OnlineLyricsPayload? {
    let items = [
      URLQueryItem(name: "id", value: String(songID)),
      URLQueryItem(name: "lv", value: "1"),
      URLQueryItem(name: "kv", value: "1"),
      URLQueryItem(name: "tv", value: "-1"),
    ]
    guard let url = OnlineLyricsHTTP.url(
      base: "https://music.163.com/api/song/lyric",
      items: items
    ) else { return nil }

    let data = try await OnlineLyricsHTTP.data(from: url, referer: Self.referer)
    let response = try JSONDecoder().decode(LegacyLyricsResponse.self, from: data)
    guard response.nolyric != true,
          let lrc = response.lrc?.lyric,
          !lrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    let translation = [response.tlyric?.lyric]
      .compactMap { $0 }
      .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    return OnlineLyricsPayload(
      text: lrc,
      translation: translation,
      isWordTimed: false
    )
  }
}

// MARK: - NetEaseEAPI

fileprivate enum NetEaseEAPI {
  private static let urlPath = "/api/song/lyric/v1"
  private static let key = Data("e82ckenh8dichen8".utf8)

  static func params(songID: Int64) -> String? {
    let json =
      "{\"id\":\(songID),\"cp\":false,\"lv\":-1,\"kv\":-1,\"tv\":-1,\"rv\":-1,\"yv\":1,\"ytv\":1,\"yrv\":1}"
    let digest = Insecure.MD5.hash(
      data: Data(("nobody" + urlPath + "use" + json + "md5forencrypt").utf8)
    )
    .map { String(format: "%02x", $0) }
    .joined()
    let text = urlPath + "-36cd479b6b5-" + json + "-36cd479b6b5-" + digest
    guard let encrypted = aesECBEncrypt(Data(text.utf8)) else { return nil }
    return encrypted.map { String(format: "%02x", $0) }.joined()
  }

  private static func aesECBEncrypt(_ data: Data) -> Data? {
    let bufferSize = data.count + kCCBlockSizeAES128
    var buffer = Data(count: bufferSize)
    var encryptedCount = 0
    let status = buffer.withUnsafeMutableBytes { bufferBytes in
      data.withUnsafeBytes { dataBytes in
        key.withUnsafeBytes { keyBytes in
          CCCrypt(
            CCOperation(kCCEncrypt),
            CCAlgorithm(kCCAlgorithmAES),
            CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
            keyBytes.baseAddress,
            key.count,
            nil,
            dataBytes.baseAddress,
            data.count,
            bufferBytes.baseAddress,
            bufferSize,
            &encryptedCount
          )
        }
      }
    }
    guard status == kCCSuccess, encryptedCount > 0 else { return nil }
    return Data(buffer.prefix(encryptedCount))
  }
}
