// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Dispatch
@testable import LDTXCapture
import Synchronization
import Testing

@Suite(.tags(.easy)) struct CaptureSessionManagerStopUnitTestSuite {
  @Test("A requested stop runs after the caller releases its last manager reference")
  func stopRunsAfterCallerReleasesManager() async {
    let sessionQueue = DispatchQueue(label: "CaptureSessionManagerStopTests.session")
    // Hold the session queue so the caller's release happens before the stop
    // work runs, as it does when Workspace close drops its capture services.
    sessionQueue.suspend()
    var manager: CaptureSessionManager? = CaptureSessionManager(
      allowedVideoDeviceIDs: nil, sessionQueue: sessionQueue)
    weak let released = manager
    let managerWasAlive = Mutex<Bool?>(nil)

    await withCheckedContinuation { continuation in
      manager?.stop {
        managerWasAlive.withLock { $0 = released != nil }
        continuation.resume()
      }
      manager = nil
      sessionQueue.resume()
    }

    expectEqual(managerWasAlive.withLock { $0 }, true)
    sessionQueue.sync {}
    expectTrue(released == nil)
  }

  @Test("A start whose manager is released before it runs fails instead of succeeding")
  func startAfterReleaseFails() async {
    let sessionQueue = DispatchQueue(label: "CaptureSessionManagerStopTests.start")
    sessionQueue.suspend()
    var manager: CaptureSessionManager? = CaptureSessionManager(
      allowedVideoDeviceIDs: nil, sessionQueue: sessionQueue)
    let result = Mutex<Result<Void, any Error>?>(nil)

    await withCheckedContinuation { continuation in
      manager?.startOnSessionQueue(
        request: CaptureSessionRequest(), handler: { _ in },
        failureHandler: { _ in },
        completionHandler: { outcome in
          result.withLock { $0 = outcome }
          continuation.resume()
        })
      manager = nil
      sessionQueue.resume()
    }

    let error = result.withLock { value -> CaptureSessionManagerError? in
      guard case .failure(let error)? = value else { return nil }
      return error as? CaptureSessionManagerError
    }
    expectEqual(error, .managerReleased)
  }
}
