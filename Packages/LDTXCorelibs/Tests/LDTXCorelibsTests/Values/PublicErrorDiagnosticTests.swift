// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import Testing

#if os(Linux)
  import FoundationEssentials
#else
  import Foundation
#endif

private let secretPath = "/Users/fixture-user/Secret Recordings/stream-key-abc123"

private enum FixtureError: Error, LocalizedError {
  case plain
  case folderUnavailable(path: String)
  case wrapped(any Error)

  var errorDescription: String? { "Fixture failed at \(secretPath)" }
}

private struct DescribedError: Error, CustomStringConvertible {
  var description: String { secretPath }
}

private enum DescribedEnumError: Error, CustomStringConvertible {
  case leaking
  var description: String { secretPath }
}

private enum PhaseError: Error, PublicErrorDiagnosticDetailProviding {
  case protocolFailure(String)
  var publicDiagnosticDetail: String? {
    switch self {
    case .protocolFailure(let phase): phase
    }
  }
}

@Suite
struct PublicErrorDiagnosticUnitTestSuite {
  @Test("LUB-1074: Swift error cases are named without associated values")
  func swiftErrorCasesAreNamedWithoutAssociatedValues() {
    let plain = PublicErrorDiagnostic(FixtureError.plain)
    let payload = PublicErrorDiagnostic(FixtureError.folderUnavailable(path: secretPath))

    expectTrue(plain.typeName.hasSuffix("FixtureError"))
    expectTrue(!plain.typeName.contains("unknown context"))
    expectEqual(plain.caseName, "plain")
    expectTrue(plain.domain == nil)
    expectEqual(payload.caseName, "folderUnavailable")
    expectTrue(!payload.description.contains("fixture-user"))
    expectTrue(payload.description.contains("case=folderUnavailable"))
  }

  @Test("LUB-1074: Custom descriptions never reach the public diagnostic")
  func customDescriptionsNeverReachThePublicDiagnostic() {
    for error in [DescribedError() as any Error, DescribedEnumError.leaking] {
      let diagnostic = PublicErrorDiagnostic(error)

      expectTrue(diagnostic.caseName == nil)
      expectTrue(!diagnostic.description.contains("fixture-user"))
    }
  }

  @Test("LUB-1074: Underlying errors are summarized recursively")
  func underlyingErrorsAreSummarizedRecursively() {
    let diagnostic = PublicErrorDiagnostic(FixtureError.wrapped(FixtureError.plain))

    expectEqual(diagnostic.caseName, "wrapped")
    expectEqual(diagnostic.underlying.map(\.caseName), ["plain"])
  }

  @Test("LUB-1074: Implementation details are public only as identifiers")
  func implementationDetailsArePublicOnlyAsIdentifiers() {
    expectEqual(PublicErrorDiagnostic(PhaseError.protocolFailure("handshake")).detail, "handshake")
    expectTrue(PublicErrorDiagnostic(PhaseError.protocolFailure(secretPath)).detail == nil)
  }

  #if canImport(Darwin)
    @Test("LUB-1074: System domains are public and other domains are redacted")
    func systemDomainsArePublicAndOtherDomainsAreRedacted() {
      let underlying = NSError(
        domain: NSPOSIXErrorDomain, code: 1, userInfo: [NSFilePathErrorKey: secretPath])
      let system = PublicErrorDiagnostic(
        NSError(
          domain: NSCocoaErrorDomain, code: 513,
          userInfo: [NSUnderlyingErrorKey: underlying, NSFilePathErrorKey: secretPath]))
      let server = PublicErrorDiagnostic(
        NSError(
          domain: "server says \(secretPath)", code: 7,
          userInfo: [NSLocalizedDescriptionKey: secretPath]))

      expectEqual(system.domain, NSCocoaErrorDomain)
      expectEqual(system.code, 513)
      expectEqual(system.underlying.map(\.domain), [NSPOSIXErrorDomain])
      expectEqual(system.underlying.map(\.code), [1])
      expectEqual(server.domain, PublicErrorDiagnostic.redactedDomain)
      expectEqual(server.code, 7)
      for diagnostic in [system, server] {
        expectTrue(!diagnostic.description.contains("fixture-user"))
      }
    }

    @Test("LUB-1074: Bridged Swift errors keep their type name")
    func bridgedSwiftErrorsKeepTheirTypeName() {
      let bridged = FixtureError.folderUnavailable(path: secretPath) as NSError
      let wrapper = NSError(
        domain: "WorkspaceOutput", code: 1, userInfo: [NSUnderlyingErrorKey: bridged])

      let diagnostic = PublicErrorDiagnostic(bridged)
      let wrapped = PublicErrorDiagnostic(wrapper)

      expectTrue(diagnostic.typeName.hasSuffix("FixtureError"))
      expectTrue(!diagnostic.typeName.contains("unknown context"))
      expectTrue(diagnostic.domain == nil)
      expectEqual(
        diagnostic.code, PublicErrorDiagnostic(FixtureError.folderUnavailable(path: "")).code)
      expectEqual(wrapped.domain, "WorkspaceOutput")
      expectEqual(wrapped.underlying.first?.typeName.hasSuffix("FixtureError"), true)
      expectTrue(!wrapped.description.contains("fixture-user"))
    }
  #endif
}
