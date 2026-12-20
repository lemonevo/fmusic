import XCTest
@testable import fmusicKit

final class CacheLimitUnitTests: XCTestCase {
  func testSwitchingUnitsPreservesBytes() {
    XCTAssertEqual(CacheLimitUnit.mb.text(for: 5_000_000_000), "5000")
    for bytes in [0, 1, 999_999, 1_234_567, 1_000_000_001, 5_000_000_000, 10_000_000_000_000] {
      for unit in CacheLimitUnit.allCases {
        XCTAssertEqual(unit.bytes(from: unit.text(for: bytes)), bytes)
      }
    }
  }

  func testInvalidLimitDoesNotBecomeUnlimited() {
    for input in ["-1", "1,5", "1e99", "NaN", ".", "1.2.3", "0.0000000001", "10000.1"] {
      XCTAssertNil(CacheLimitUnit.gb.bytes(from: input))
    }
    XCTAssertEqual(CacheLimitUnit.gb.bytes(from: " .5 "), 500_000_000)
    XCTAssertEqual(CacheLimitUnit.mb.bytes(from: ""), 0)
  }
}
