// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

extension Ldtx_Workspace_V4_WebWidgetComponent {
  /// The saved loopback access. An absent or unspecified mode means every port, and ports outside
  /// 1...65535 are dropped. A mode this version does not recognize, as written by a later
  /// version, denies loopback access: an unknown value never widens access. Setting it writes the mode and, for `.ports`, the sorted ports; other
  /// modes keep the saved ports so that switching back restores them.
  public var loopbackFetch: WebWidgetLoopbackFetchAccess {
    get {
      switch loopbackFetchAccess {
      case .denied: .denied
      case .listedPorts:
        .ports(
          Set(
            loopbackFetchPorts.filter(
              WorkspaceBundleValidatorV4.webWidgetLoopbackPortRange.contains
            )
            .map(Int.init)))
      case .unrecognized: .denied
      case .allPorts, .unspecified, nil: .allPorts
      }
    }
    set {
      switch newValue {
      case .denied:
        loopbackFetchAccess = .denied
      case .ports(let ports):
        loopbackFetchAccess = .listedPorts
        loopbackFetchPorts = ports.sorted().compactMap(UInt32.init(exactly:))
      case .allPorts:
        loopbackFetchAccess = .allPorts
      }
    }
  }
}
