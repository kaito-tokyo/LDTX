// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#if os(Linux)
  import FoundationEssentials
#else
  import Foundation
#endif

/// The color of a launcher entry's icon, chosen from a fixed palette of system colors that adapt
/// to light and dark appearance.
public enum WorkspaceLauncherColor: String, Codable, CaseIterable, Sendable {
  case red, orange, yellow, green, blue, purple, pink, gray
}

/// A link the user opens while working with a Workspace, such as YouTube Studio, or an
/// application the user opens without a URL.
///
/// The launcher is not part of output, so it is kept outside the protobuf documents and is
/// decoded permissively: unknown keys are ignored, missing keys take defaults, and entries that
/// cannot be decoded are dropped.
public struct WorkspaceLauncherEntry: Codable, Equatable, Identifiable, Sendable {
  /// Identifies the entry while it is in memory, so editors keep rows apart without relying on
  /// positions. It is not saved and takes no part in equality: entries read from the same file
  /// compare equal.
  public let id = UUID()
  public var name: String
  public var url: String
  /// The application that opens `url`. `nil` opens it in the default application. With an empty
  /// `url`, the application is opened by itself.
  public var applicationBundleIdentifier: String?
  /// The color of the entry's icon. `nil` is the standard icon color.
  public var color: WorkspaceLauncherColor?

  public init(
    name: String = "", url: String = "", applicationBundleIdentifier: String? = nil,
    color: WorkspaceLauncherColor? = nil
  ) {
    self.name = name
    self.url = url
    self.applicationBundleIdentifier = applicationBundleIdentifier
    self.color = color
  }

  /// `url` when it is an absolute `http` or `https` URL with a host; otherwise `nil`.
  public var openableURL: URL? {
    guard let url = URL(string: url.trimmingCharacters(in: .whitespaces)),
      let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
      let host = url.host(), !host.isEmpty
    else { return nil }
    return url
  }

  /// Whether the entry opens its application without a URL: `url` is empty and an application
  /// is named.
  public var opensApplicationOnly: Bool {
    url.trimmingCharacters(in: .whitespaces).isEmpty && applicationBundleIdentifier != nil
  }

  /// Whether the entry can be opened: it has an openable URL or opens its application only.
  public var isOpenable: Bool { openableURL != nil || opensApplicationOnly }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.name == rhs.name && lhs.url == rhs.url
      && lhs.applicationBundleIdentifier == rhs.applicationBundleIdentifier
      && lhs.color == rhs.color
  }

  private enum CodingKeys: String, CodingKey {
    case name, url, applicationBundleIdentifier, color
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? ""
    url = (try? container.decodeIfPresent(String.self, forKey: .url)) ?? ""
    let application = try? container.decodeIfPresent(
      String.self, forKey: .applicationBundleIdentifier)
    applicationBundleIdentifier = application.flatMap { $0.isEmpty ? nil : $0 }
    // An unknown color name, such as one from a later version, is the standard color.
    color = (try? container.decodeIfPresent(String.self, forKey: .color))
      .flatMap(WorkspaceLauncherColor.init(rawValue:))
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(name, forKey: .name)
    try container.encode(url, forKey: .url)
    try container.encodeIfPresent(applicationBundleIdentifier, forKey: .applicationBundleIdentifier)
    try container.encodeIfPresent(color, forKey: .color)
  }
}

/// The launcher of a Workspace, stored as `launcher.json` in the package.
public struct WorkspaceLauncher: Codable, Equatable, Sendable {
  public static let fileName = "launcher.json"

  public var entries: [WorkspaceLauncherEntry]

  public init(entries: [WorkspaceLauncherEntry] = []) {
    self.entries = entries
  }

  private enum CodingKeys: String, CodingKey {
    case entries
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    var entries: [WorkspaceLauncherEntry] = []
    if var list = try? container.nestedUnkeyedContainer(forKey: .entries) {
      while !list.isAtEnd {
        if let entry = try? list.decode(WorkspaceLauncherEntry.self) {
          entries.append(entry)
        } else if (try? list.decode(DiscardedValue.self)) == nil {
          break
        }
      }
    }
    self.entries = entries
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(entries, forKey: .entries)
  }

  /// Reads `launcher.json` from a package. A missing or unreadable file is an empty launcher, so
  /// the launcher never prevents a Workspace from opening.
  public static func read(at bundleURL: URL) -> WorkspaceLauncher {
    guard let data = try? Data(contentsOf: bundleURL.appendingPathComponent(fileName)) else {
      return WorkspaceLauncher()
    }
    return decode(data)
  }

  public static func decode(_ data: Data) -> WorkspaceLauncher {
    (try? JSONDecoder().decode(WorkspaceLauncher.self, from: data)) ?? WorkspaceLauncher()
  }

  public func encodedData() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(self)
  }
}

/// Consumes one JSON value of any type, so that a list can skip an entry it cannot decode.
private struct DiscardedValue: Decodable {
  init(from decoder: any Decoder) throws {}
}
