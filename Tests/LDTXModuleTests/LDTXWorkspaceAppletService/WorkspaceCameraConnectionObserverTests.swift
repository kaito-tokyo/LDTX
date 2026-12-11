// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXWorkspaceAppletService
import Testing

@Suite(.tags(.easy))
@MainActor
struct WorkspaceCameraConnectionObserverUnitTestSuite {
  private static let connected = Notification.Name("WorkspaceCameraConnectionObserverTests")

  @MainActor private final class Retries {
    var count = 0
  }

  private func makeObserver(
    center: NotificationCenter, pending: Set<String>, retries: Retries
  ) -> WorkspaceCameraConnectionObserver {
    WorkspaceCameraConnectionObserver(
      center: center, name: Self.connected,
      connectedCameraID: { $0.userInfo?["id"] as? String },
      pendingCameraIDs: { pending },
      retry: { retries.count += 1 })
  }

  private func connect(_ id: String, on center: NotificationCenter) async {
    center.post(name: Self.connected, object: nil, userInfo: ["id": id])
    // The observer hops to the main actor before deciding; let that run.
    for _ in 0..<10 { await Task.yield() }
  }

  @Test(
    "LUB-1075: Synchronize capture again only for cameras the last synchronization missed",
    arguments: [
      (pending: Set(["camera-a"]), connected: "camera-a", retries: 1),
      (pending: Set(["camera-a"]), connected: "camera-b", retries: 0),
      (pending: Set<String>(), connected: "camera-a", retries: 0),
    ])
  func retriesOnlyForMissedCameras(pending: Set<String>, connected: String, retries: Int) async {
    let center = NotificationCenter()
    let count = Retries()
    let observer = makeObserver(center: center, pending: pending, retries: count)
    await connect(connected, on: center)
    expectEqual(count.count, retries)
    observer.invalidate()
  }

  @Test("LUB-1075: Stop retrying after the Workspace stops observing connections")
  func stopsRetryingAfterInvalidation() async {
    let center = NotificationCenter()
    let count = Retries()
    let observer = makeObserver(center: center, pending: ["camera-a"], retries: count)
    observer.invalidate()
    await connect("camera-a", on: center)
    expectEqual(count.count, 0)
  }
}
