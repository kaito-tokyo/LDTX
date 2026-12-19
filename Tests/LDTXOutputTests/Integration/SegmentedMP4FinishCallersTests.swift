// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXAudioKit
import Synchronization
import Testing

extension OutputTestSuite {
  @Suite
  struct SegmentedMP4FinishCallersTests {
    @Test("LUB-1060: A later finish gets the first finish's result")
    func laterFinishGetsTheFirstFinishResult() {
      let results = Mutex<[String]>([])
      let record: SegmentedMP4FinishCallers.Handler = { result in
        results.withLock {
          switch result {
          case .success: $0.append("success")
          case .failure(let error): $0.append((error as NSError).domain)
          }
        }
      }
      var callers = SegmentedMP4FinishCallers()

      callers.join(record)
      #expect(results.withLock { $0 }.isEmpty)
      callers.complete(.failure(NSError(domain: "Writer", code: 1)))
      #expect(results.withLock { $0 } == ["Writer"])
      callers.join(record)
      callers.complete(.success(()))
      #expect(results.withLock { $0 } == ["Writer", "Writer"])
    }
  }
}
