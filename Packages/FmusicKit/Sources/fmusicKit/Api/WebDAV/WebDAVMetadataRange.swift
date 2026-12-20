import Foundation

/// All sizes are exclusive byte offsets. Never request a prefix twice.
enum WebDAVMetadataRange {
  static let initial = 128 * 1024
  static let maximum = 2 * 1024 * 1024

  static func requiredBytes(_ data: Data, extension ext: String) -> Int {
    if data.starts(with: [0x66, 0x4C, 0x61, 0x43]) {
      var offset = 4
      while offset + 4 <= data.count {
        let last = data[offset] & 0x80 != 0
        let block = Int(data[offset + 1]) << 16 | Int(data[offset + 2]) << 8 | Int(data[offset + 3])
        offset += 4 + block
        if last { return min(maximum, offset) }
        if offset > data.count { break }
      }
      return min(maximum, offset + initial)
    }
    if data.count >= 10, data.starts(with: [0x49, 0x44, 0x33]) {
      let length = data[6 ..< 10].reduce(0) { ($0 << 7) | Int($1 & 0x7f) }
      return min(maximum, 10 + length + 32 * 1024)
    }
    // MP4 tags may live beyond the first atom. Preserve the previous read budget.
    return ["m4a", "mp4", "aiff", "aif"].contains(ext) ? maximum : initial
  }

  static func validate(_ response: HTTPURLResponse, requested: Range<Int>) throws -> Int? {
    if response.statusCode == 200 && requested.lowerBound == 0 { return nil }
    guard response.statusCode == 206,
          let header = response.value(forHTTPHeaderField: "Content-Range"),
          header.lowercased().hasPrefix("bytes ") else { throw WebDAVError.unreadableRange }
    let parts = header.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
    let bounds = parts.first?.split(separator: "-", omittingEmptySubsequences: false) ?? []
    guard parts.count == 2, bounds.count == 2,
          Int(bounds[0]) == requested.lowerBound, let end = Int(bounds[1]), requested.contains(end),
          parts[1] == "*" || (Int(parts[1]) ?? 0) > end,
          end == requested.upperBound - 1 || Int(parts[1]) == end + 1
    else { throw WebDAVError.unreadableRange }
    return end + 1 - requested.lowerBound
  }
}
