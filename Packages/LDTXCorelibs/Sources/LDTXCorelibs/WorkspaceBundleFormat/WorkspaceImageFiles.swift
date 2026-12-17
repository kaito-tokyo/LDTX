// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Image files shown by Image Video Components, kept at `Images/<image_internal_id>/`.
public enum WorkspaceImageFiles {
  /// The file name extensions an image may have, in lowercase.
  public static let pathExtensions: Set<String> = [
    "png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "webp",
  ]

  static let files = WorkspaceResourceFiles(
    directoryName: "Images", pathExtensions: pathExtensions)

  static func isValidBaseName(_ name: String) -> Bool {
    files.isValidBaseName(name)
  }

  public static func imageURL(
    for component: Ldtx_Workspace_V4_ImageComponent, in images: [Int64: URL]
  ) -> URL? {
    guard let id = component.imageInternalID, id > 0 else { return nil }
    return images[id]
  }

  /// Checks that `url` names a regular file with a supported extension; its content is not read.
  static func validateImage(at url: URL) throws {
    #if os(macOS)
      let accessed = url.startAccessingSecurityScopedResource()
      defer { if accessed { url.stopAccessingSecurityScopedResource() } }
    #endif
    guard url.isFileURL, isValidBaseName(url.lastPathComponent) else {
      throw CocoaError(.fileReadInvalidFileName, userInfo: [NSURLErrorKey: url])
    }
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard attributes[.type] as? FileAttributeType == .typeRegular else {
      throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
    }
  }

  /// Resolves one image per ID, using the first supported basename in lexical order.
  public static func read(at bundleURL: URL) throws -> [Int64: URL] {
    try files.read(at: bundleURL)
  }

  /// Copies images into `cacheURL` and returns their copies, keyed by the same IDs.
  ///
  /// See ``WorkspaceModelFiles/stage(_:in:)``; images follow the same rules.
  public static func stage(_ images: [Int64: URL], in cacheURL: URL) throws -> [Int64: URL] {
    try WorkspaceResourceFiles.stage(images, in: cacheURL)
  }

  /// Copies every image from its source into `bundleURL`, keeping its ID and basename.
  static func write(_ images: [Int64: URL], to bundleURL: URL) throws {
    try files.write(images, to: bundleURL)
  }
}
