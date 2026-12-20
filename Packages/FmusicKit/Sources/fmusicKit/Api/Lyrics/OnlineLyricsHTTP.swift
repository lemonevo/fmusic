//
//  OnlineLyricsHTTP.swift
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

// MARK: - OnlineLyricsProvider

protocol OnlineLyricsProvider: Sendable {
  var source: OnlineLyricsSource { get }
  func search(_ query: OnlineLyricsQuery) async throws -> [OnlineLyricsCandidate]
  func lyrics(for candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsPayload?
  func artworkURL(for candidate: OnlineLyricsCandidate) async -> URL?
}

extension OnlineLyricsProvider {
  func artworkURL(for candidate: OnlineLyricsCandidate) async -> URL? {
    candidate.artworkURL
  }
}

// MARK: - OnlineLyricsHTTP

enum OnlineLyricsHTTP {
  private static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 10
    configuration.timeoutIntervalForResource = 15
    configuration.httpMaximumConnectionsPerHost = 4
    return URLSession(configuration: configuration)
  }()

  private static let userAgent: String = {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    guard let version, !version.isEmpty else { return "fmusic" }
    return "fmusic/\(version)"
  }()

  static func data(from url: URL, referer: String? = nil) async throws -> Data {
    guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
      throw URLError(.unsupportedURL)
    }
    var secureURL = url
    if scheme == "http", var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
      components.scheme = "https"
      secureURL = components.url ?? url
    }

    var request = URLRequest(url: secureURL)
    request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    if let referer {
      request.setValue(referer, forHTTPHeaderField: "Referer")
    }
    return try await data(for: request)
  }

  static func data(for request: URLRequest) async throws -> Data {
    guard let url = request.url,
          let scheme = url.scheme?.lowercased(),
          scheme == "https" || scheme == "http"
    else { throw URLError(.unsupportedURL) }

    var request = request
    if scheme == "http",
       var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
      components.scheme = "https"
      request.url = components.url ?? url
    }
    if request.value(forHTTPHeaderField: "User-Agent") == nil {
      request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    }
    if request.value(forHTTPHeaderField: "Accept") == nil {
      request.setValue("application/json", forHTTPHeaderField: "Accept")
    }

    let (data, response) = try await session.data(for: request)
    if let httpResponse = response as? HTTPURLResponse,
       !(200 ..< 300).contains(httpResponse.statusCode) {
      throw URLError(.badServerResponse)
    }
    guard data.count <= 8 * 1024 * 1024 else {
      throw URLError(.dataLengthExceedsMaximum)
    }
    return data
  }

  static func url(base: String, items: [URLQueryItem]) -> URL? {
    guard var components = URLComponents(string: base) else { return nil }
    components.queryItems = items
    return components.url
  }
}
