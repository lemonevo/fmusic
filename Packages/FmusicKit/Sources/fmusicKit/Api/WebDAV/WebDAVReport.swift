import Foundation

public struct WebDAVReport: Codable, Sendable {
  public struct Failure: Codable, Sendable {
    public let path: String
    public let reason: String
    let key: String
    let kind: String
  }

  public var finished = Date()
  public var added = 0
  public var updated = 0
  public var removed = 0
  public var skipped = 0
  public var lyrics = 0
  public var covers = 0
  public var failures = [Failure]()
  public var truncated = false
  public var cleanupSkipped = false
  public var partialRetry = false

  public var heldPaths = Set<String>()
  @TaskLocal public static var approved = Set<String>()
  @TaskLocal public static var retry: WebDAVReport?

  public static func latest(_ info: AccountInfo) -> Self? {
    guard let data = UserDefaults.standard.data(forKey: LibraryPreferences.key(info, "sync", "latest")) else { return nil }
    return try? JSONDecoder().decode(Self.self, from: data)
  }

  public static func lastSuccess(_ info: AccountInfo) -> Date? {
    UserDefaults.standard.object(forKey: LibraryPreferences.key(info, "sync", "success")) as? Date
  }

  mutating func save(_ info: AccountInfo) {
    finished = Date()
    if !cleanupSkipped && failures.isEmpty && !partialRetry {
      UserDefaults.standard.set(finished, forKey: LibraryPreferences.key(info, "sync", "success"))
    }
    if let data = try? JSONEncoder().encode(self) {
      UserDefaults.standard.set(data, forKey: LibraryPreferences.key(info, "sync", "latest"))
    }
  }
}
