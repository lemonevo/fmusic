import CryptoKit
import Foundation

/// Metadata only. The index is disposable and scoped to one account.
struct WebDAVScanIndex: Codable, Sendable {
  struct Version: Codable, Sendable, Equatable {
    let size: Int
    let date: Date?
    let etag: String?

    init(_ entry: WebDAVEntry) {
      size = entry.size
      date = entry.lastModified
      etag = entry.etag
    }

    func matches(_ entry: WebDAVEntry) -> Bool {
      (etag != nil || date != nil) && self == Version(entry)
    }
  }

  struct Attachment: Codable, Sendable {
    let path: String
    let version: Version
    let digest: Data

    init(_ entry: WebDAVEntry, data: Data) {
      path = entry.relativePath
      version = Version(entry)
      digest = Data(SHA256.hash(data: data))
    }

    func matches(_ entry: WebDAVEntry?) -> Bool {
      guard let entry else { return false }
      return entry.relativePath == path && version.matches(entry)
    }

    /// Never remove an online replacement or a user's edited file.
    func owns(_ url: URL) -> Bool {
      guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
      return Data(SHA256.hash(data: data)) == digest
    }
  }

  var complete = false
  var audio = [String: Version]()
  var lyrics = [String: Attachment]()
  var covers = [String: Attachment]()
  var embeddedCovers = Set<String>()

  static func load(from url: URL?) -> Self {
    guard let url, let data = try? Data(contentsOf: url, options: .mappedIfSafe),
          let value = try? PropertyListDecoder().decode(Self.self, from: data) else { return Self() }
    return value
  }

  func persist(at url: URL?) async throws {
    guard let url else { return }
    try Task.checkCancellation()
    try await Task.detached(priority: .utility) { try save(to: url) }.value
  }

  func save(to url: URL) throws {
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    try encoder.encode(self).write(to: url, options: .atomic)
  }

  static let lyricExtensions = ["yrc", "YRC", "qrc", "QRC", "krc", "KRC", "lrc", "LRC"]
  static let imageExtensions = ["jpg", "jpeg", "png", "JPG", "JPEG", "PNG"]

  static func lyricPaths(for audio: WebDAVEntry) -> [String] {
    let base = (audio.relativePath as NSString).deletingPathExtension
    return lyricExtensions.map { base + "." + $0 }
  }

  static func coverPaths(in directory: String) -> [String] {
    let prefix = directory.isEmpty ? "" : directory + "/"
    var result = [String]()
    for name in ["cover", "folder", "front"] {
      for ext in ["jpg", "jpeg", "png"] {
        for spelling in [name, name.capitalized, name.uppercased()] {
          result.append(prefix + spelling + "." + ext)
          result.append(prefix + spelling + "." + ext.uppercased())
        }
      }
    }
    return result
  }
}
