// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Files kept in a Workspace bundle at `<directoryName>/<internal_id>/<original basename>`.
///
/// Vision models and images share this layout. An ID always names the same file, so reading,
/// staging and writing never rename or reassign one.
struct WorkspaceResourceFiles: Sendable {
  var directoryName: String
  var pathExtensions: Set<String>

  func isValidBaseName(_ name: String) -> Bool {
    !name.isEmpty && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
      && pathExtensions.contains((name as NSString).pathExtension.lowercased())
  }

  static func validateDirectory(_ url: URL) throws {
    if FileManager.default.fileExists(atPath: url.path) {
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      guard attributes[.type] as? FileAttributeType == .typeDirectory else {
        throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
      }
    }
  }

  /// Resolves one file per ID, using the first supported basename in lexical order.
  func read(at bundleURL: URL) throws -> [Int64: URL] {
    let root = bundleURL.appendingPathComponent(directoryName, isDirectory: true)
    try Self.validateDirectory(root)
    guard FileManager.default.fileExists(atPath: root.path) else { return [:] }
    var files: [Int64: URL] = [:]
    for directory in try FileManager.default.contentsOfDirectory(
      at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
    {
      guard let id = Int64(directory.lastPathComponent), id > 0,
        directory.lastPathComponent == String(id)
      else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: directory]) }
      try Self.validateDirectory(directory)
      let candidates = try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil
      )
      .filter { isValidBaseName($0.lastPathComponent) }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
      if let selected = candidates.first {
        files[id] = selected
      }
    }
    return files
  }

  /// Copies files into `cacheURL` and returns their copies, keyed by the same IDs.
  ///
  /// A Document must not keep URLs into its package, which the framework
  /// replaces while saving. An ID always names the same file, so an
  /// existing copy for an ID and basename is reused instead of copied again.
  static func stage(_ files: [Int64: URL], in cacheURL: URL) throws -> [Int64: URL] {
    let manager = FileManager.default
    var staged: [Int64: URL] = [:]
    for (id, source) in files {
      let directory = cacheURL.appendingPathComponent(String(id), isDirectory: true)
      let target = directory.appendingPathComponent(source.lastPathComponent)
      if !manager.fileExists(atPath: target.path) {
        #if os(macOS)
          let accessed = source.startAccessingSecurityScopedResource()
          defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        #endif
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: temporary) }
        try manager.copyItem(at: source, to: temporary)
        try manager.moveItem(at: temporary, to: target)
      }
      staged[id] = target
    }
    return staged
  }

  /// Copies every file from its source into `bundleURL`, keeping its ID and basename.
  func write(_ files: [Int64: URL], to bundleURL: URL) throws {
    let manager = FileManager.default
    let root = bundleURL.appendingPathComponent(directoryName, isDirectory: true)
    // Validate before removing anything: a symlinked root must not lead removal outside.
    try Self.validateDirectory(root)
    try removeUnlisted(files, in: root)
    guard !files.isEmpty else { return }
    try manager.createDirectory(at: root, withIntermediateDirectories: true)
    for (id, source) in files.sorted(by: { $0.key < $1.key }) {
      let directory = root.appendingPathComponent(String(id), isDirectory: true)
      try Self.validateDirectory(directory)
      try manager.createDirectory(at: directory, withIntermediateDirectories: true)
      let target = directory.appendingPathComponent(source.lastPathComponent)
      // Writing a package onto itself leaves its own files in place.
      if source.standardizedFileURL.resolvingSymlinksInPath()
        == target.standardizedFileURL.resolvingSymlinksInPath()
      {
        continue
      }
      #if os(macOS)
        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }
      #endif
      let staged = directory.appendingPathComponent(UUID().uuidString)
      defer { try? manager.removeItem(at: staged) }
      try manager.copyItem(at: source, to: staged)
      if manager.fileExists(atPath: target.path) { try manager.removeItem(at: target) }
      try manager.moveItem(at: staged, to: target)
    }
  }

  /// Removes the ID directories of an earlier save that `files` no longer lists, so that a
  /// package written in place does not keep, or read back, files nothing refers to.
  private func removeUnlisted(_ files: [Int64: URL], in root: URL) throws {
    let manager = FileManager.default
    guard manager.fileExists(atPath: root.path) else { return }
    for name in try manager.contentsOfDirectory(atPath: root.path) {
      guard let id = Int64(name), files[id] == nil else { continue }
      try manager.removeItem(at: root.appendingPathComponent(name, isDirectory: true))
    }
  }
}
