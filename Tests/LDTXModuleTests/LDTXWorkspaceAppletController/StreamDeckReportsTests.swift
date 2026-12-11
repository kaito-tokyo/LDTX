// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

@testable import LDTXWorkspaceAppletController
import Testing

@Suite(.tags(.easy)) struct StreamDeckReportsUnitTestSuite {
  private func report(_ keys: [Int] = []) -> [UInt8] {
    var bytes: [UInt8] = [1, 0, 15, 0] + Array(repeating: 0, count: 15)
    for key in keys { bytes[4 + key] = 1 }
    return bytes
  }

  @Test("LUB-1063: Held keys repeated reports and malformed reports")
  func heldKeysRepeatedReportsAndMalformedReports() {
    var state = StreamDeckPressState()
    state.seed(report([1]))
    expectTrue(state.receive(report([1])).isEmpty)
    expectTrue(state.receive(report([1])).isEmpty)
    expectTrue(state.receive(report()).isEmpty)
    expectTrue(state.receive(report([1])).isEmpty)
    expectTrue(state.receive([1, 0]).isEmpty)
    expectTrue(state.receive([2, 0] + Array(repeating: 0, count: 17)).isEmpty)
    expectTrue(state.receive(report([1])).isEmpty)
    expectEqual(state.receive(report([0, 1, 2, 14])), [0, 2])
    expectEqual(state.receive(report()), [1])
    expectTrue(state.receive(report()).isEmpty)
    state = StreamDeckPressState()
    state.seed(report([0]))
    expectTrue(state.receive(report([0])).isEmpty)
  }

  @Test("LUB-1063: Image chunk boundaries and padding") func imageChunkBoundariesAndPadding() {
    for size in [1, 1016, 1017, 2032, 2033] {
      let image = (0..<size).map { UInt8($0 % 251) }
      var restored: [UInt8] = []
      for offset in stride(from: 0, to: size, by: 1016) {
        let bytes = StreamDeckImageReport.make(image: image, key: 2, offset: offset)
        let count = Int(bytes[4]) | (Int(bytes[5]) << 8)
        expectEqual(bytes.count, 1024)
        expectEqual(Array(bytes.prefix(3)), [2, 7, 2])
        expectEqual(Int(bytes[6]) | (Int(bytes[7]) << 8), offset / 1016)
        expectEqual(bytes[3], (offset + count == size ? 1 : 0))
        expectTrue(bytes[(8 + count)...].allSatisfy { $0 == 0 })
        restored += bytes[8..<(8 + count)]
      }
      expectEqual(restored, image)
    }
  }

  @Test("LUB-1063: Malformed reports preserve held state") func malformedReportsPreserveHeldState()
  {
    for index in [0, 1, 2, 3, 4, 18] {
      var state = StreamDeckPressState()
      state.seed(report([0]))
      expectTrue(state.receive(report([0])).isEmpty)
      var malformed = report()
      malformed[index] = 0xff
      expectTrue(state.receive(malformed).isEmpty)
      // A malformed release must not turn a repeated held report into a press.
      expectTrue(state.receive(report([0])).isEmpty)
      expectTrue(state.receive(report()).isEmpty)
      expectEqual(state.receive(report([0])), [0])
    }
  }

  @Test("LUB-1063: Malformed initial snapshot does not consume first press")
  func malformedInitialSnapshotDoesNotConsumeFirstPress() {
    var state = StreamDeckPressState()
    var malformed = report()
    malformed[2] = 14
    state.seed(malformed)
    expectTrue(state.receive(report([1])).isEmpty)
    expectEqual(state.receive(report()), [1])
  }

  @Test("LUB-1063: First press works without initial snapshot", arguments: 0..<5)
  func firstPressWorksWithoutInitialSnapshot(key: Int) {
    var state = StreamDeckPressState()
    expectEqual(state.receive(report([key])), (key == 1 ? [] : [key]))
    expectTrue(state.receive(report([key])).isEmpty)
    expectEqual(state.receive(report()), (key == 1 ? [key] : []))
  }

  @Test("LUB-1063: Start pause fires only on key up") func startPauseFiresOnlyOnKeyUp() {
    var state = StreamDeckPressState()
    expectTrue(state.receive(report()).isEmpty)
    for _ in 0..<3 {
      expectTrue(state.receive(report([1])).isEmpty)
      for _ in 0..<100 {
        expectTrue(state.receive(report([1])).isEmpty)
      }
      expectTrue(state.receive([1, 0]).isEmpty)
      expectTrue(state.receive(report([1])).isEmpty)
      expectEqual(state.receive(report()), [1])
      expectTrue(state.receive(report()).isEmpty)
    }
  }

  @Test("LUB-1063: Start pause release cannot change target or control state")
  func startPauseReleaseCannotChangeTargetOrControlState() {
    var state = StreamDeckPressState()
    expectTrue(state.receive(report([1]), generation: 1).isEmpty)
    // A repeated held report in a new frame must not rearm the release.
    expectTrue(state.receive(report([1]), generation: 2).isEmpty)
    expectTrue(state.receive(report(), generation: 2).isEmpty)
    expectTrue(state.receive(report([1]), generation: 2).isEmpty)
    expectEqual(state.receive(report(), generation: 2), [1])
    // Even if the visible state returns to its old value, its generation changed.
    expectTrue(state.receive(report([1]), generation: 2).isEmpty)
    expectTrue(state.receive(report(), generation: 4).isEmpty)
  }

  @Test("LUB-1063: Immediate actions fire on key down without delay", arguments: [0, 2, 3, 4])
  func immediateActionsFireOnKeyDownWithoutDelay(key: Int) {
    var state = StreamDeckPressState()
    expectTrue(state.receive(report()).isEmpty)
    for _ in 0..<3 {
      expectEqual(state.receive(report([key])), [key])
      expectTrue(state.receive(report([key])).isEmpty)
      expectTrue(state.receive(report()).isEmpty)
    }
  }
}
