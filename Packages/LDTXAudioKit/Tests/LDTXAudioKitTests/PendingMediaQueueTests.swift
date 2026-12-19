// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXAudioKit
import XCTest

final class PendingMediaQueueTests: XCTestCase {
  func testQueueKeepsOrderAcrossCompaction() {
    var queue = PendingMediaQueue<Int>()
    queue.append(contentsOf: 0..<3_000)
    for expected in 0..<2_000 {
      XCTAssertEqual(queue.removeFirst(), expected)
    }
    queue.append(3_000)
    XCTAssertEqual(queue.count, 1_001)
    XCTAssertEqual(queue.first, 2_000)
    XCTAssertEqual(queue.last, 3_000)
    queue.replaceFirst(with: -1)
    XCTAssertEqual(queue.removeFirst(), -1)
    queue.sort(by: >)
    XCTAssertEqual(queue.first, 3_000)
    XCTAssertEqual(queue.count, 1_000)
    while !queue.isEmpty { queue.removeFirst() }
    XCTAssertNil(queue.first)
    XCTAssertNil(queue.last)
  }
}
