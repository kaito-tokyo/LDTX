// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

public enum WorkspaceModelFiles {
  static let files = WorkspaceResourceFiles(
    directoryName: "VisionModels", pathExtensions: ["mlmodel", "mlpackage"])

  static func isValidBaseName(_ name: String) -> Bool {
    files.isValidBaseName(name)
  }

  public static func modelURL(
    for vision: Ldtx_Workspace_V4_LdtxSceneDetectorVision, in models: [Int64: URL]
  ) -> URL? {
    guard let id = vision.modelInternalID, id > 0 else { return nil }
    return models[id]
  }

  static func validateModel(at url: URL) throws {
    #if os(macOS)
      let accessed = url.startAccessingSecurityScopedResource()
      defer { if accessed { url.stopAccessingSecurityScopedResource() } }
    #endif
    guard url.isFileURL, isValidBaseName(url.lastPathComponent) else {
      throw CocoaError(.fileReadInvalidFileName, userInfo: [NSURLErrorKey: url])
    }
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    if url.pathExtension.lowercased() == "mlmodel" {
      guard attributes[.type] as? FileAttributeType == .typeRegular else {
        throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
      }
      return
    }
    guard attributes[.type] as? FileAttributeType == .typeDirectory else {
      throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
    }
    let manifest = url.appendingPathComponent("Manifest.json")
    let manifestAttributes = try FileManager.default.attributesOfItem(atPath: manifest.path)
    guard manifestAttributes[.type] as? FileAttributeType == .typeRegular else {
      throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: manifest])
    }
    func validateContents(_ directory: URL) throws {
      for file in try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil)
      {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        switch attributes[.type] as? FileAttributeType {
        case .typeDirectory: try validateContents(file)
        case .typeRegular: break
        default: throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: file])
        }
      }
    }
    try validateContents(url)
  }

  /// Resolves one model per ID, using the first supported basename in lexical order.
  public static func read(at bundleURL: URL) throws -> [Int64: URL] {
    try files.read(at: bundleURL)
  }

  /// Copies models into `cacheURL` and returns their copies, keyed by the same IDs.
  ///
  /// A Document must not keep URLs into its package, which the framework
  /// replaces while saving. A model ID always names the same model, so an
  /// existing copy for an ID and basename is reused instead of copied again.
  public static func stage(_ models: [Int64: URL], in cacheURL: URL) throws -> [Int64: URL] {
    try WorkspaceResourceFiles.stage(models, in: cacheURL)
  }

  /// Copies every model from its source into `bundleURL`, keeping its ID and basename.
  static func write(_ models: [Int64: URL], to bundleURL: URL) throws {
    try files.write(models, to: bundleURL)
  }
}
