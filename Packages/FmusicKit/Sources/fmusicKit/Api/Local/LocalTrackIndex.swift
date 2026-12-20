import Foundation
import CryptoKit

/// Account-local evidence. The database remains authoritative for the song ID and path.
struct LocalTrackStamp: Codable, Sendable {
  let resource: String
  let size: Int
  let duration: Int
  let digest: Data
  let tailDigest: Data?

  static func read(_ url: URL, duration: Int) throws -> Self {
    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
    guard let volume = attrs[.systemNumber] as? NSNumber, let inode = attrs[.systemFileNumber] as? NSNumber,
          let size = (attrs[.size] as? NSNumber)?.intValue, size > 0 else { throw CocoaError(.fileReadCorruptFile) }
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var hash = SHA256()
    // Leave tag headers and trailers out of the samples for large audio files.
    for offset in Set([size / 4, size / 2, size * 3 / 4]).sorted() {
      try file.seek(toOffset: UInt64(offset))
      let count = min(8192, size - offset)
      guard let data = try file.read(upToCount: count), data.count == count else { throw CocoaError(.fileReadUnknown) }
      hash.update(data: data)
    }
    // Tag editors can resize a leading ID3/FLAC block. Compare audio relative to EOF too.
    var tail: Data?
    if size >= 262144 {
      var samples = SHA256()
      for distance in [245760, 131072, 32768] {
        try file.seek(toOffset: UInt64(size - distance))
        guard let bytes = try file.read(upToCount: 4096), bytes.count == 4096 else { throw CocoaError(.fileReadUnknown) }
        samples.update(data: bytes)
      }
      tail = Data(samples.finalize())
    }
    return Self(resource: "\(volume):\(inode)", size: size, duration: duration, digest: Data(hash.finalize()), tailDigest: tail)
  }

  func matches(_ other: Self) -> Bool {
    guard duration == other.duration else { return false }
    if size == other.size { return digest == other.digest }
    return resource == other.resource && tailDigest != nil && tailDigest == other.tailDigest
  }
}

struct LocalTrackIndex: Sendable {
  struct Record: Codable, Sendable {
    let id: String
    let stamp: LocalTrackStamp
  }
  private let old: [String: Record]
  private let known: [String: String]
  private let resources: [String: [String]]
  private var claimed = Set<String>()
  private(set) var records = [String: Record]()

  init(known: [String: String], saved: [String: Record]) {
    self.known = known
    let valid = saved.filter { known[$0.key] == $0.value.id }
    old = valid
    resources = Dictionary(grouping: valid.keys) { valid[$0]!.stamp.resource }
  }

  func hasRecord(_ path: String) -> Bool { old[path] != nil }

  mutating func resolve(path: String, stamp: LocalTrackStamp, root: URL) -> String {
    var selected: String?
    if let prior = old[path], prior.stamp.matches(stamp) {
      selected = prior.id
    } else if let paths = resources[stamp.resource], paths.count == 1,
              let previous = paths.first, let record = old[previous], record.stamp.matches(stamp),
              !FileManager.default.fileExists(atPath: root.appendingPathComponent(previous).path) {
      selected = record.id
    } else if old[path] == nil {
      // Bootstrap libraries created before the identity index.
      selected = known[path]
    }
    let id: String
    if let selected, !claimed.contains(selected) { id = selected }
    else { id = "local_song_" + UUID().uuidString }
    claimed.insert(id)
    records[path] = Record(id: id, stamp: stamp)
    return id
  }

  func save(to url: URL?, retainingPrevious: Bool) throws {
    guard let url else { return }
    let current = retainingPrevious ? old.merging(records) { _, new in new } : records
    try PropertyListEncoder().encode(current).write(to: url, options: .atomic)
  }

  static func load(_ url: URL?) -> [String: Record] {
    guard let url, let data = try? Data(contentsOf: url) else { return [:] }
    return (try? PropertyListDecoder().decode([String: Record].self, from: data)) ?? [:]
  }
}
