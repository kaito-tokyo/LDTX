// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import Observation

/// Edits the application-wide Twitch stream key configurations shown in Settings.
///
/// Every change is written to the Keychain immediately through ``WorkspaceAppletData``,
/// whose observable collection also feeds the Workspace inspectors' Twitch stream key picker.
/// Each write starts from the collection currently in the Keychain, so a failed load never
/// lets a save replace configurations the app could not read.
@MainActor
@Observable
public final class TwitchStreamKeySettingsModel {
  private let appletData: WorkspaceAppletData
  public private(set) var loadErrorMessage: String?

  public init(appletData: WorkspaceAppletData = .shared) {
    self.appletData = appletData
  }

  public var configurations: [TwitchStreamKeyConfiguration] {
    appletData.twitchStreamKeyConfigurations
  }

  public func reload() {
    do {
      _ = try appletData.loadTwitchStreamKeyConfigurations()
      loadErrorMessage = nil
    } catch {
      loadErrorMessage = error.localizedDescription
    }
  }

  /// Saves `draft` as a new configuration, or replaces the configuration with the same ID.
  /// - Returns: The configuration as saved, with surrounding whitespace removed.
  @discardableResult
  public func save(_ draft: TwitchStreamKeyConfiguration) throws -> TwitchStreamKeyConfiguration {
    var stored = try loadForWriting()
    let configuration = Self.normalized(draft)
    if let message = Self.validationMessage(for: configuration, among: stored) {
      throw StreamKeySettingsError(message: message)
    }
    if let index = stored.firstIndex(where: { $0.id == configuration.id }) {
      stored[index] = configuration
    } else {
      stored.append(configuration)
    }
    try appletData.saveTwitchStreamKeyConfigurations(stored)
    return configuration
  }

  public func delete(id: TwitchStreamKeyConfiguration.ID) throws {
    var stored = try loadForWriting()
    stored.removeAll { $0.id == id }
    try appletData.saveTwitchStreamKeyConfigurations(stored)
  }

  /// Describes the first problem that prevents `draft` from being saved, or returns `nil`.
  /// Fields are compared after removing surrounding whitespace, as ``save(_:)`` stores them.
  public static func validationMessage(
    for draft: TwitchStreamKeyConfiguration,
    among configurations: [TwitchStreamKeyConfiguration]
  ) -> String? {
    let configuration = normalized(draft)
    let others = configurations.filter { $0.id != configuration.id }
    if configuration.name.isEmpty { return String(localized: "Enter a name.") }
    if configuration.serverURL.isEmpty { return String(localized: "Enter a server URL.") }
    if configuration.streamKey.isEmpty { return String(localized: "Enter a stream key.") }
    if (try? configuration.destination()) == nil {
      return String(
        localized:
          "The server URL must be an rtmp:// URL, or an rtmps:// URL on port 443, with one path component."
      )
    }
    if others.contains(where: { normalized($0).name == configuration.name }) {
      return String(localized: "Another stream key already uses this name.")
    }
    if others.contains(where: { normalized($0).streamKey == configuration.streamKey }) {
      return String(localized: "Another configuration already uses this stream key.")
    }
    return nil
  }

  static func normalized(_ configuration: TwitchStreamKeyConfiguration)
    -> TwitchStreamKeyConfiguration
  {
    var normalized = configuration
    normalized.name = configuration.name.trimmingCharacters(in: .whitespacesAndNewlines)
    normalized.serverURL = configuration.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
    normalized.streamKey = configuration.streamKey.trimmingCharacters(in: .whitespacesAndNewlines)
    return normalized
  }

  private func loadForWriting() throws -> [TwitchStreamKeyConfiguration] {
    do {
      let stored = try appletData.loadTwitchStreamKeyConfigurations()
      loadErrorMessage = nil
      return stored
    } catch {
      loadErrorMessage = error.localizedDescription
      throw error
    }
  }
}
