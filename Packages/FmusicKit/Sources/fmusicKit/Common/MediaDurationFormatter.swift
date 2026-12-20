import Foundation

public enum MediaDurationFormatter {
  /// Whole elapsed seconds, consistent with the player. Zero means unknown.
  public static func text(milliseconds: Int?) -> String? {
    guard let milliseconds, milliseconds > 0 else { return nil }
    let seconds = milliseconds / 1000
    let tail = String(format: "%02d", seconds % 60)
    guard seconds >= 3600 else { return "\(seconds / 60):\(tail)" }
    let minutes = String(format: "%02d", (seconds / 60) % 60)
    return "\(seconds / 3600):\(minutes):\(tail)"
  }
}
