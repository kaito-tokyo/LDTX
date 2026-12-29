// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#if os(Linux)
  import FoundationEssentials
#else
  import Foundation
#endif

/// A named Twitch ingest server and stream key managed as one unit.
///
/// Twitch accepts the same RTMPS client subset that LDTX uses for YouTube, so a configuration
/// resolves to a ``RTMPSDestination`` and is published by the shared RTMPS publisher.
public struct TwitchStreamKeyConfiguration: Codable, Identifiable, Equatable, Sendable,
  CustomStringConvertible, CustomDebugStringConvertible
{
  /// Twitch's globally routed RTMPS ingest endpoint, which selects a nearby ingest server.
  public static let defaultServerURL = "rtmps://ingest.global-contribute.live-video.net/app"

  public var id: String
  public var name: String
  public var serverURL: String
  public var streamKey: String

  /// Query fields remain part of the stored key, including the bandwidth-test flag.
  private static let bandwidthTestQueryItem = "bandwidthtest=true"

  public var isBandwidthTest: Bool {
    get {
      streamKeyQuery?.split(separator: "&").contains(Substring(Self.bandwidthTestQueryItem))
        == true
    }
    set {
      guard newValue != isBandwidthTest else { return }
      let parts = streamKey.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
      var items = (streamKeyQuery ?? "").split(separator: "&", omittingEmptySubsequences: false)
        .filter { !$0.isEmpty && $0.split(separator: "=", maxSplits: 1).first != "bandwidthtest" }
      if newValue { items.append(Substring(Self.bandwidthTestQueryItem)) }
      let query = items.isEmpty ? "" : "?" + items.joined(separator: "&")
      streamKey = String(parts.first ?? "") + query
    }
  }

  private var streamKeyQuery: String? {
    Self.query(in: streamKey)
  }

  public static func query(in streamKey: String) -> String? {
    streamKey.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
      .dropFirst().first.map(String.init)
  }

  public init(
    id: String = UUID().uuidString, name: String = "",
    serverURL: String = TwitchStreamKeyConfiguration.defaultServerURL, streamKey: String = ""
  ) {
    self.id = id
    self.name = name
    self.serverURL = serverURL
    self.streamKey = streamKey
  }

  public func destination() throws -> RTMPSDestination {
    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !streamKey.isEmpty,
      streamKey == streamKey.trimmingCharacters(in: .whitespacesAndNewlines),
      let url = URL(string: serverURL), url.user == nil, url.password == nil,
      url.query == nil, url.fragment == nil
    else { throw RTMPSError.invalidDestination }
    return try RTMPSDestination(ingestionURL: url, streamName: streamKey)
  }

  public var description: String { "TwitchStreamKeyConfiguration(<redacted>)" }
  public var debugDescription: String { description }
}

/// Reflection shows no stored values, matching the redacted description.
extension TwitchStreamKeyConfiguration: CustomReflectable {
  public var customMirror: Mirror { Mirror(self, children: []) }
}
