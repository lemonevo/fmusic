import Foundation

/// Decimal MB and GB, with enough fractional digits to round-trip each byte.
public enum CacheLimitUnit: Int, Sendable, CaseIterable {
  case mb, gb

  private var digits: Int { self == .mb ? 6 : 9 }
  private var scale: Int { self == .mb ? 1_000_000 : 1_000_000_000 }

  public func text(for bytes: Int) -> String {
    guard bytes > 0 else { return "" }
    let whole = String(bytes / scale)
    var fraction = String(format: "%0*d", digits, bytes % scale)
    while fraction.last == "0" { fraction.removeLast() }
    return fraction.isEmpty ? whole : whole + "." + fraction
  }

  public func bytes(from input: String) -> Int? {
    let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if raw.isEmpty { return 0 }
    let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count <= 2, raw != ".", parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
          let whole = Int(parts[0].isEmpty ? "0" : String(parts[0])),
          whole <= 10_000_000_000_000 / scale else { return nil }
    let fraction = parts.count == 2 ? String(parts[1]) : ""
    guard fraction.count <= digits,
          let units = Int(fraction + String(repeating: "0", count: digits - fraction.count)) else { return nil }
    let result = whole * scale + units
    return result <= 10_000_000_000_000 ? result : nil
  }
}
