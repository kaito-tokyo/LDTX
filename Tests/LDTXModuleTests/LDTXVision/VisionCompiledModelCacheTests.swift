// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXVision
import Testing

@Suite(.tags(.easy))
struct VisionCompiledModelCacheUnitTestSuite {
  @Test("LUB-1023.5: Eviction keeps only the most recently used compiled models")
  func evictionKeepsMostRecentlyUsedModels() throws {
    let fileManager = FileManager.default
    let directory = fileManager.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? fileManager.removeItem(at: directory) }
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    let limit = VisionImageClassifierService.compiledModelCacheLimit
    var models: [URL] = []
    for index in 0..<(limit + 3) {
      let url = directory.appending(path: "\(index).mlmodelc", directoryHint: .isDirectory)
      try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
      try fileManager.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: TimeInterval(index))],
        ofItemAtPath: url.path(percentEncoded: false))
      models.append(url)
    }
    let unrelated = directory.appending(path: "notes.txt")
    try Data().write(to: unrelated)

    // The oldest model is the one just stored; it must survive however old it looks.
    VisionImageClassifierService.evictCompiledModels(
      in: directory, keeping: models[0], fileManager: fileManager)

    let remaining = Set(
      try fileManager.contentsOfDirectory(atPath: directory.path(percentEncoded: false)))
    let expected = Set(
      ([models[0]] + models.suffix(limit - 1)).map(\.lastPathComponent) + ["notes.txt"])
    expectEqual(remaining, expected)
  }
}
