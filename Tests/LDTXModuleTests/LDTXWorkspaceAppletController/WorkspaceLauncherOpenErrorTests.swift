// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXWorkspaceAppletController
import Testing

@Suite(.tags(.easy)) struct WorkspaceLauncherOpenErrorUnitTestSuite {
  @Test("A launcher error keeps its explanation as the NSError the Workspace alert shows")
  func bridgedErrorKeepsExplanation() {
    // reportError stores errors as NSError, and the alert reads localizedDescription and
    // localizedFailureReason. LocalizedError still provides them through the bridge although
    // errorUserInfo adds only the underlying error.
    let error = WorkspaceLauncherOpenError(name: "Studio", isInvalidURL: true) as NSError
    expectEqual(error.localizedDescription, "“Studio” could not be opened.")
    expectEqual(
      error.localizedFailureReason,
      "The link must be an http or https URL, or empty to open only the application.")

    let missing =
      WorkspaceLauncherOpenError(name: "OBS", isApplicationMissing: true) as NSError
    expectEqual(missing.localizedDescription, "“OBS” could not be opened.")
    expectEqual(missing.localizedFailureReason, "The application is not installed.")

    let underlying = CocoaError(.fileNoSuchFile)
    let opened = WorkspaceLauncherOpenError(name: "Chat", underlyingError: underlying) as NSError
    expectEqual(opened.localizedDescription, "“Chat” could not be opened.")
    expectEqual((opened.userInfo[NSUnderlyingErrorKey] as? NSError)?.code, underlying.errorCode)
  }
}
