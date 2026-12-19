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
