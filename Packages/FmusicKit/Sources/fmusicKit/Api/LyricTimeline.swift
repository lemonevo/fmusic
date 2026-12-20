import Foundation

/// Maps audio time to the original row, including after a backwards seek.
public struct LyricTimeline: Sendable {
  private let entries: [(start: Int, row: Int)]
  private let fileOffset: Int

  public init(_ lyrics: StructuredLyrics) {
    fileOffset = lyrics.offset
    guard lyrics.synced else { entries = []; return }
    entries = lyrics.line.enumerated().compactMap { row, line in
      line.start.map { (start: $0, row: row) }
    }.sorted { a, b in a.start == b.start ? a.row < b.row : a.start < b.start }
  }

  public func line(at seconds: Double, userOffsetMs: Int) -> Int {
    guard seconds.isFinite else { return -1 }
    let time = (seconds * 1000 + Double(fileOffset) + Double(userOffsetMs)).nextUp
    var lower = 0
    var upper = entries.count
    while lower < upper {
      let mid = lower + (upper - lower) / 2
      if Double(entries[mid].start) <= time { lower = mid + 1 } else { upper = mid }
    }
    return lower == 0 ? -1 : entries[lower - 1].row
  }
}
