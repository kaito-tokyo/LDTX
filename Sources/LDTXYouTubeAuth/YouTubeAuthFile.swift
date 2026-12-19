// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

#if !LDTX_DISTRIBUTION
  final class YouTubeAuthFile {
    struct Contents: Codable {
      var oauthClientJSON: Data?
      var authorizations: [String: Data] = [:]

      init() {}

      init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        oauthClientJSON = try container.decodeIfPresent(Data.self, forKey: .oauthClientJSON)
        authorizations =
          try container.decodeIfPresent(
            [String: Data].self, forKey: .authorizations) ?? [:]
      }
    }

    let url: URL

    init(url: URL) { self.url = url }

    func read() throws -> Contents {
      let data = try Data(contentsOf: url)
      if data.isEmpty { return Contents() }
      return try JSONDecoder().decode(Contents.self, from: data)
    }

    func update(_ change: (inout Contents) -> Void) throws {
      var contents = try read()
      change(&contents)
      let data = try JSONEncoder().encode(contents)
      try writeOwnerOnly(data)
    }

    /// Writes through a temporary file that is created with mode 0600 and then renamed over
    /// the file, so the secrets are never readable by others, even for a moment.
    private func writeOwnerOnly(_ data: Data) throws {
      let temporary = url.deletingLastPathComponent()
        .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
      let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
      guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
      do {
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path, url.path) == 0 else {
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
      } catch {
        unlink(temporary.path)
        throw error
      }
    }
  }
#endif
