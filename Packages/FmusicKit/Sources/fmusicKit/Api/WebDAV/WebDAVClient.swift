//
//  WebDAVClient.swift
//  fmusicKit
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//

import Foundation
import os.log

// MARK: - WebDAVEntry

struct WebDAVEntry: Sendable {
  let relativePath: String
  let isDirectory: Bool
  let size: Int
  let lastModified: Date?
  let contentType: String?
  var etag: String? = nil

  var fileName: String {
    (relativePath as NSString).lastPathComponent
  }

  var fileExtension: String {
    (fileName as NSString).pathExtension.lowercased()
  }

  var directoryPath: String {
    (relativePath as NSString).deletingLastPathComponent
  }

  var fileNameWithoutExtension: String {
    (fileName as NSString).deletingPathExtension
  }
}

// MARK: - WebDAVError

enum WebDAVError: LocalizedError, Sendable {
  case invalidBaseURL
  case unauthorized
  case digestNotSupported
  case requestFailed(statusCode: Int)
  case invalidResponse
  case unreadableRange
  case listingLimit(Int)
  case incompleteScan(Int)

  var errorDescription: String? {
    switch self {
    case .invalidBaseURL:
      return L10n.tr("The WebDAV URL is invalid.")
    case .unauthorized:
      return L10n.tr("WebDAV login failed. Please check username and password.")
    case .digestNotSupported:
      return L10n
        .tr("This WebDAV server requires Digest authentication, which is not supported yet.")
    case let .requestFailed(statusCode):
      return L10n.tr("WebDAV request failed with status code %d.", statusCode)
    case .invalidResponse:
      return L10n.tr("The WebDAV server returned an unexpected response.")
    case let .listingLimit(limit):
      return L10n.tr("WebDAV scan exceeded %d entries. Select a smaller folder.", limit)
    case let .incompleteScan(count):
      return L10n.tr("WebDAV could not read %d items. Existing tracks were kept. Please sync again.", count)
    case .unreadableRange:
      return L10n.tr("The WebDAV server did not return the requested byte range.")
    }
  }
}

// The DAV listing's ETag belongs to the DAV resource. A redirected download
// can have a different ETag even when it serves exactly the same bytes.
final class WebDAVMetadataRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    var redirected = request
    redirected.setValue(nil, forHTTPHeaderField: "If-Match")
    redirected.setValue(task.originalRequest?.value(forHTTPHeaderField: "Range"), forHTTPHeaderField: "Range")
    redirected.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    completionHandler(redirected)
  }
}

// MARK: - WebDAVClient

final class WebDAVClient: @unchecked Sendable {
  let baseURL: URL
  private let credentials: LoginCredentials
  private let log = OSLog(subsystem: "fmusic", category: "WebDAVClient")

  /// One session for all WebDAV accounts and requests. Creating a URLSession per
  /// request is expensive and leaks connection pools.
  private static let sharedSession: URLSession = {
    let configuration = URLSessionConfiguration.default
    configuration.waitsForConnectivity = true
    configuration.timeoutIntervalForRequest = 60
    configuration.timeoutIntervalForResource = 3600
    configuration.httpMaximumConnectionsPerHost = 8
    return URLSession(configuration: configuration)
  }()

  private let session: URLSession

  init(baseURL: URL, credentials: LoginCredentials, session: URLSession? = nil) {
    self.session = session ?? Self.sharedSession
    self.baseURL = Self.normalizedBaseURL(baseURL)
    self.credentials = credentials
  }

  static func normalizedBaseURL(_ baseURL: URL) -> URL {
    guard !baseURL.absoluteString.hasSuffix("/") else { return baseURL }
    var normalizedURL = baseURL
    normalizedURL.appendPathComponent("")
    return normalizedURL
  }

  static func requestHeaders(for credentials: LoginCredentials) -> [String: String] {
    var headers = credentials.httpHeaders
    guard !credentials.username.isEmpty else { return headers }
    let token = Data("\(credentials.username):\(credentials.password)".utf8)
      .base64EncodedString()
    headers["Authorization"] = "Basic \(token)"
    return headers
  }

  var requestHeaders: [String: String] {
    Self.requestHeaders(for: credentials)
  }

  static func absoluteURL(baseURL: URL, relativePath: String) -> URL {
    var url = baseURL
    for component in relativePath.split(separator: "/") {
      url.appendPathComponent(String(component))
    }
    return url
  }

  func absoluteURL(for relativePath: String) -> URL {
    Self.absoluteURL(baseURL: baseURL, relativePath: relativePath)
  }

  func propfind(relativePath: String, depth: Int = 1) async throws -> [WebDAVEntry] {
    var request = URLRequest(url: absoluteURL(for: relativePath))
    request.httpMethod = "PROPFIND"
    request.setValue("\(depth)", forHTTPHeaderField: "Depth")
    request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.httpBody = Data(Self.propfindBody.utf8)
    applyHeaders(to: &request)

    var retries = 0
    while true {
      try Task.checkCancellation()
      do {
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        try validate(response: response)
        guard let http = response as? HTTPURLResponse, [200, 207].contains(http.statusCode)
        else { throw WebDAVError.invalidResponse }
        return try WebDAVMultiStatusParser(baseURL: baseURL).parse(data: data, directory: relativePath)
      } catch {
        try Task.checkCancellation()
        guard let delay = Self.listingRetryDelay(for: error, retries: retries) else { throw error }
        retries += 1
        try await Task.sleep(for: delay)
      }
    }
  }

  static func listingRetryDelay(for error: Error, retries: Int) -> Duration? {
    guard (0 ..< 2).contains(retries) else { return nil }
    switch error {
    case let url as URLError where [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(url.code):
      break
    case WebDAVError.requestFailed(let code) where [408, 502, 503, 504].contains(code):
      break
    default:
      return nil
    }
    return .milliseconds(retries == 0 ? 400 : 1200)
  }

  func fetchData(relativePath: String, maximumBytes: Int) async throws -> Data {
    var request = URLRequest(url: absoluteURL(for: relativePath))
    request.cachePolicy = .reloadIgnoringLocalCacheData
    applyHeaders(to: &request)
    let (bytes, response) = try await session.bytes(for: request)
    defer { bytes.task.cancel() }
    try validate(response: response)
    guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= maximumBytes
    else { throw WebDAVError.invalidResponse }
    var data = Data()
    for try await byte in bytes {
      guard data.count < maximumBytes else { throw WebDAVError.invalidResponse }
      data.append(byte)
    }
    return data
  }

  func metadataPrefix(for entry: WebDAVEntry) async throws -> Data {
    let cap = min(entry.size > 0 ? entry.size : Int.max, WebDAVMetadataRange.maximum)
    var target = min(cap, WebDAVMetadataRange.initial)
    var data = Data()
    data.reserveCapacity(target)
    while data.count < target {
      try Task.checkCancellation()
      let range = data.count ..< target
      var request = URLRequest(url: absoluteURL(for: entry.relativePath))
      request.cachePolicy = .reloadIgnoringLocalCacheData
      applyHeaders(to: &request)
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
      if let etag = entry.etag, etag.hasPrefix("\""), etag.hasSuffix("\"") {
        request.setValue(etag, forHTTPHeaderField: "If-Match")
      }
      let (bytes, response) = try await session.bytes(for: request, delegate: WebDAVMetadataRedirect())
      defer { bytes.task.cancel() }
      try validate(response: response)
      guard let http = response as? HTTPURLResponse else { throw WebDAVError.invalidResponse }
      let expected = try WebDAVMetadataRange.validate(http, requested: range)
      if let expected {
        guard (http.expectedContentLength < 0 || http.expectedContentLength == expected),
              (entry.size <= 0 || expected == range.count)
        else { throw WebDAVError.unreadableRange }
      }
      for try await byte in bytes {
        data.append(byte)
        if data.count == target {
          if expected != nil { break }
          // A server ignoring Range sent a full stream. Stop as soon as tags fit.
          target = min(cap, WebDAVMetadataRange.requiredBytes(data, extension: entry.fileExtension))
          if data.count >= target { return data }
        }
      }
      guard let expected else {
        if entry.size > 0 && data.count < min(entry.size, target) { throw WebDAVError.unreadableRange }
        return data
      }
      guard data.count == range.lowerBound + expected else { throw WebDAVError.unreadableRange }
      if expected < range.count { break }
      target = min(cap, WebDAVMetadataRange.requiredBytes(data, extension: entry.fileExtension))
    }
    return data
  }

  func download(relativePath: String, to destination: URL, delegate: URLSessionTaskDelegate? = nil) async throws {
    var request = URLRequest(url: absoluteURL(for: relativePath))
    applyHeaders(to: &request)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    let (temporaryURL, response) = try await session.download(for: request, delegate: delegate)
    defer { try? FileManager.default.removeItem(at: temporaryURL) }
    try validate(response: response)
    guard (response as? HTTPURLResponse)?.statusCode == 200,
          response.mimeType?.lowercased() != "text/html" else { throw WebDAVError.invalidResponse }
    try FileManager.default.moveItem(at: temporaryURL, to: destination)
  }

  private func applyHeaders(to request: inout URLRequest) {
    for (field, value) in requestHeaders {
      request.setValue(value, forHTTPHeaderField: field)
    }
  }

  private func validate(response: URLResponse) throws {
    guard let httpResponse = response as? HTTPURLResponse else {
      throw WebDAVError.invalidResponse
    }
    if httpResponse.statusCode == 401 {
      let authenticate = httpResponse.value(forHTTPHeaderField: "WWW-Authenticate") ?? ""
      if authenticate.lowercased().hasPrefix("digest") {
        throw WebDAVError.digestNotSupported
      }
      throw WebDAVError.unauthorized
    }
    guard (200 ..< 300).contains(httpResponse.statusCode) else {
      throw WebDAVError.requestFailed(statusCode: httpResponse.statusCode)
    }
  }

  private static let propfindBody = """
  <?xml version="1.0" encoding="utf-8"?>
  <d:propfind xmlns:d="DAV:">
    <d:prop>
      <d:displayname/>
      <d:resourcetype/>
      <d:getcontentlength/>
      <d:getcontenttype/>
      <d:getlastmodified/>
      <d:getetag/>
    </d:prop>
  </d:propfind>
  """
}

// MARK: - WebDAVMultiStatusParser

final class WebDAVMultiStatusParser: NSObject, XMLParserDelegate {
  private let baseURL: URL
  private let basePath: String
  // One formatter per response instead of one per PROPFIND entry: creating a
  // DateFormatter is far more expensive than parsing the date itself.
  private let httpDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter
  }()

  private var entries = [WebDAVEntry]()
  private var currentHref: String?
  private var currentIsDirectory = false
  private var currentSize = 0
  private var currentContentType: String?
  private var currentLastModified: Date?
  private var currentETag: String?
  private var propertyETag: String?
  private var elements = [String]()
  private var requestedDirectory = ""
  private var sawDirectory = false
  private var valid = true
  private var hasResourceType = false
  private var propStatus: Int?
  private var propertyDirectory: Bool?
  private var propertySize: Int?
  private var propertyContentType: String?
  private var propertyModified: Date?
  private var currentText = ""
  private var isInsideResourceType = false

  init(baseURL: URL) {
    self.baseURL = baseURL
    self.basePath = baseURL.path.hasSuffix("/")
      ? String(baseURL.path.dropLast())
      : baseURL.path
  }

  func parse(data: Data, directory: String) throws -> [WebDAVEntry] {
    requestedDirectory = directory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    sawDirectory = false
    valid = true
    elements.removeAll()
    entries.removeAll()
    let parser = XMLParser(data: data)
    parser.delegate = self
    parser.shouldProcessNamespaces = false
    // XMLParser can emit complete entries before reporting a truncated document.
    guard parser.parse(), parser.parserError == nil, valid, sawDirectory, elements.isEmpty
    else { throw WebDAVError.invalidResponse }
    return entries
  }

  func parser(
    _ parser: XMLParser,
    didStartElement elementName: String,
    namespaceURI: String?,
    qualifiedName qName: String?,
    attributes attributeDict: [String: String] = [:]
  ) {
    let name = localName(of: elementName)
    if elements.isEmpty && name != "multistatus" { valid = false }
    elements.append(name)
    currentText = ""
    switch name {
    case "response":
      guard elements.count == 2 else { valid = false; return }
      hasResourceType = false
      currentHref = nil
      currentIsDirectory = false
      currentSize = 0
      currentContentType = nil
      currentLastModified = nil
      currentETag = nil
    case "propstat":
      propStatus = nil
      propertyDirectory = nil
      propertySize = nil
      propertyContentType = nil
      propertyModified = nil
      propertyETag = nil
    case "resourcetype":
      propertyDirectory = false
      isInsideResourceType = true
    case "collection":
      if isInsideResourceType { propertyDirectory = true }
    default:
      break
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    currentText += string
  }

  func parser(
    _ parser: XMLParser,
    didEndElement elementName: String,
    namespaceURI: String?,
    qualifiedName qName: String?
  ) {
    let name = localName(of: elementName)
    let value = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
    elements.removeLast()
    switch name {
    case "href" where elements.last == "response":
      if currentHref != nil { valid = false }
      currentHref = value
    case "status":
      let code = value.split(whereSeparator: { $0.isWhitespace }).dropFirst().first.flatMap { Int($0) }
      guard let code else { valid = false; return }
      if elements.last == "propstat" {
        propStatus = code
      } else if !(200 ..< 300).contains(code) {
        valid = false
      }
    case "getcontentlength":
      propertySize = Int(value)
    case "getcontenttype":
      propertyContentType = value.isEmpty ? nil : value
    case "getetag":
      propertyETag = value.isEmpty ? nil : value
    case "getlastmodified":
      propertyModified = httpDateFormatter.date(from: value)
    case "resourcetype":
      isInsideResourceType = false
    case "propstat":
      // Optional properties often have a separate 404 block. Never use its values.
      guard let propStatus else { valid = false; return }
      if (200 ..< 300).contains(propStatus) {
        if let propertyDirectory {
          hasResourceType = true
          currentIsDirectory = propertyDirectory
        }
        if let propertySize { currentSize = propertySize }
        if let propertyContentType { currentContentType = propertyContentType }
        if let propertyModified { currentLastModified = propertyModified }
        if let propertyETag { currentETag = propertyETag }
      } else if propStatus != 404 || propertyDirectory != nil {
        valid = false
      }
    case "response":
      appendCurrentEntry()
    default:
      break
    }
    currentText = ""
  }

  private func appendCurrentEntry() {
    guard hasResourceType, let href = currentHref, !href.isEmpty,
          let relativePath = relativePath(for: href)
    else { valid = false; return }
    if relativePath == requestedDirectory {
      if !currentIsDirectory { valid = false }
      sawDirectory = true
      return
    }
    guard !relativePath.isEmpty,
          (relativePath as NSString).deletingLastPathComponent == requestedDirectory
    else { valid = false; return }
    entries.append(WebDAVEntry(
      relativePath: relativePath,
      isDirectory: currentIsDirectory,
      size: currentSize,
      lastModified: currentLastModified,
      contentType: currentContentType,
      etag: currentETag
    ))
  }

  private func relativePath(for href: String) -> String? {
    let resolvedURL: URL?
    if href.hasPrefix("http://") || href.hasPrefix("https://") {
      resolvedURL = URL(string: href)
    } else {
      resolvedURL = URL(string: href, relativeTo: baseURL)?.absoluteURL
    }
    guard let resolvedURL else { return nil }
    let path = resolvedURL.path
    if path == basePath || path == basePath + "/" { return "" }
    guard path.hasPrefix(basePath + "/") else { return nil }
    return String(path.dropFirst(basePath.count + 1))
  }

  private func localName(of elementName: String) -> String {
    guard let separator = elementName.firstIndex(of: ":") else { return elementName }
    return String(elementName[elementName.index(after: separator)...])
  }
}
