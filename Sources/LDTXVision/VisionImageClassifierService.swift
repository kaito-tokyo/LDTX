// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

@preconcurrency import CoreImage
import CoreML
import CryptoKit
import Foundation
import Vision

/// Performs image classification off the main actor.
public actor VisionImageClassifierService {
  private let modelContainer: CoreMLModelContainer
  public nonisolated let modelInformation: ModelInformation

  /// The model metadata key, in `creatorDefined`, for how images are fitted to the input.
  /// LDTXVisionTraining writes it and `ModelInformation` reads it.
  public static let cropAndScaleMetadataKey = "tokyo.kaito.LDTX.cropAndScale"

  public struct ModelInformation: Equatable, Sendable {
    public let cropAndScaleAction: ImageCropAndScaleAction
    public let description: String?
    public let author: String?
    public let inputWidth: Int?
    public let inputHeight: Int?

    public init(
      creatorDefined: [String: String], description: String? = nil, author: String? = nil,
      inputWidth: Int? = nil, inputHeight: Int? = nil
    ) {
      switch creatorDefined[VisionImageClassifierService.cropAndScaleMetadataKey] {
      case "scaleFit": cropAndScaleAction = .scaleToFit
      case "scaleFill": cropAndScaleAction = .scaleToFill
      case "scaleFitRotate90CCW": cropAndScaleAction = .scaleToFitPlus90CCWRotation
      case "scaleFillRotate90CCW": cropAndScaleAction = .scaleToFillPlus90CCWRotation
      default: cropAndScaleAction = .centerCrop
      }
      self.description = description
      self.author = author
      self.inputWidth = inputWidth
      self.inputHeight = inputHeight
    }

    fileprivate init(model: MLModel) {
      self.init(description: model.modelDescription)
    }

    fileprivate init(description: MLModelDescription) {
      let input = description.inputDescriptionsByName.sorted(by: { $0.key < $1.key })
        .compactMap { $0.value.imageConstraint }.first
      self.init(
        creatorDefined: description.metadata[.creatorDefinedKey] as? [String: String] ?? [:],
        description: description.metadata[.description] as? String,
        author: description.metadata[.author] as? String,
        inputWidth: input?.pixelsWide, inputHeight: input?.pixelsHigh)
    }
  }

  public init(model: sending MLModel) throws {
    let description = model.modelDescription
    guard description.inputDescriptionsByName.values.contains(where: { $0.type == .image }),
      let label = description.predictedFeatureName,
      let labelType = description.outputDescriptionsByName[label]?.type,
      labelType == .string || labelType == .int64,
      let probabilities = description.predictedProbabilitiesName,
      description.outputDescriptionsByName[probabilities]?.type == .dictionary
    else {
      throw CocoaError(
        .coderInvalidValue,
        userInfo: [NSLocalizedDescriptionKey: "The model must be an image classifier."])
    }
    self.modelInformation = ModelInformation(model: model)
    self.modelContainer = try CoreMLModelContainer(model: model)
  }

  public func classify(image: CIImage) async throws -> String {
    try await classifyResult(image: image).displayText
  }

  public func classifyResult(image: CIImage) async throws -> VisionClassificationResult {
    var request = CoreMLRequest(model: modelContainer)
    request.cropAndScaleAction = modelInformation.cropAndScaleAction
    let observations = try await request.perform(on: image)
    guard let results = observations as? [ClassificationObservation] else {
      throw CocoaError(
        .coderInvalidValue,
        userInfo: [NSLocalizedDescriptionKey: "The model did not return image classifications."])
    }
    return VisionClassificationResult(
      candidates: results.map {
        .init(label: $0.identifier, confidence: $0.confidence)
      })
  }

  @concurrent public static func loadModel(
    at url: URL,
    configuration: MLModelConfiguration = .init(),
    noCompile: Bool = false,
    cachesDirectory: URL = URL.cachesDirectory.appending(
      path: "tokyo.kaito.LDTX", directoryHint: .isDirectory),
    fileManager: FileManager = .default
  ) async throws -> MLModel {
    let digest = try modelDigest(at: url, fileManager: fileManager)
    let hexString = digest.map { String(format: "%02x", $0) }.joined()
    let targetURL = cachesDirectory.appending(
      path: "\(hexString).mlmodelc", directoryHint: .isDirectory)

    if !noCompile, !fileManager.fileExists(atPath: targetURL.path(percentEncoded: false)) {
      let compiledURL = try await MLModel.compileModel(at: url)
      try fileManager.createDirectory(
        at: cachesDirectory, withIntermediateDirectories: true)
      do {
        try fileManager.moveItem(at: compiledURL, to: targetURL)
      } catch {
        try? fileManager.removeItem(at: compiledURL)
        guard fileManager.fileExists(atPath: targetURL.path(percentEncoded: false)) else {
          throw error
        }
      }
      evictCompiledModels(in: cachesDirectory, keeping: targetURL, fileManager: fileManager)
    } else {
      // The modification date records the last use, which eviction keeps the newest of.
      try? fileManager.setAttributes(
        [.modificationDate: Date()], ofItemAtPath: targetURL.path(percentEncoded: false))
    }

    return try MLModel(contentsOf: targetURL, configuration: configuration)
  }

  /// The number of compiled models kept in the cache, the most recently used first.
  static let compiledModelCacheLimit = 8

  /// Removes the least recently used compiled models beyond `compiledModelCacheLimit`.
  /// Eviction is best effort; a model that cannot be removed stays until the next compile.
  static func evictCompiledModels(
    in cachesDirectory: URL, keeping keptURL: URL, fileManager: FileManager
  ) {
    let key = URLResourceKey.contentModificationDateKey
    guard
      let entries = try? fileManager.contentsOfDirectory(
        at: cachesDirectory, includingPropertiesForKeys: [key])
    else { return }
    let models =
      entries
      .filter {
        $0.pathExtension == "mlmodelc" && $0.lastPathComponent != keptURL.lastPathComponent
      }
      .map { url in
        (url, (try? url.resourceValues(forKeys: [key]))?.contentModificationDate ?? .distantPast)
      }
      .sorted { $0.1 > $1.1 }
    for (url, _) in models.dropFirst(compiledModelCacheLimit - 1) {
      try? fileManager.removeItem(at: url)
    }
  }

  @concurrent public static func readModelInformation(
    at url: URL,
    cachesDirectory: URL = URL.cachesDirectory.appending(
      path: "tokyo.kaito.LDTX", directoryHint: .isDirectory)
  ) async throws -> ModelInformation {
    let accessed = url.startAccessingSecurityScopedResource()
    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
    let digest = try modelDigest(at: url, fileManager: .default)
    let name = digest.map { String(format: "%02x", $0) }.joined() + ".mlmodelc"
    let asset = try MLModelAsset(url: cachesDirectory.appendingPathComponent(name))
    return try await ModelInformation(description: asset.modelDescription)
  }

  private static func modelDigest(at url: URL, fileManager: FileManager) throws -> SHA384.Digest {
    let attributes = try fileManager.attributesOfItem(atPath: url.path)
    if attributes[.type] as? FileAttributeType == .typeRegular {
      return SHA384.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))
    }
    guard url.pathExtension.lowercased() == "mlpackage",
      attributes[.type] as? FileAttributeType == .typeDirectory
    else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url]) }
    var files: [(path: String, url: URL)] = []
    func visit(_ directory: URL, prefix: String) throws {
      for child in try fileManager.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil)
      {
        let path = prefix + child.lastPathComponent
        let attributes = try fileManager.attributesOfItem(atPath: child.path)
        switch attributes[.type] as? FileAttributeType {
        case .typeDirectory: try visit(child, prefix: path + "/")
        case .typeRegular: files.append((path, child))
        default: throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: child])
        }
      }
    }
    try visit(url, prefix: "")
    var hash = SHA384()
    for file in files.sorted(by: { $0.path < $1.path }) {
      hash.update(data: Data(file.path.utf8))
      hash.update(data: Data([0]))
      let digest = SHA384.hash(data: try Data(contentsOf: file.url, options: .mappedIfSafe))
      hash.update(data: Data(digest))
    }
    return hash.finalize()
  }
}

public struct VisionClassificationResult: Equatable, Sendable {
  public struct Candidate: Equatable, Sendable {
    public let label: String
    public let confidence: Float
    public init(label: String, confidence: Float) {
      self.label = label
      self.confidence = confidence
    }
  }

  public let candidates: [Candidate]
  public init(candidates: [Candidate]) { self.candidates = candidates }

  public var topCandidate: Candidate? {
    candidates.reduce(nil as Candidate?) { best, candidate in
      guard let best else { return candidate }
      return candidate.confidence > best.confidence ? candidate : best
    }
  }

  public var displayText: String {
    candidates.map {
      "\($0.label): \(String(format: "%.1f%%", $0.confidence * 100))"
    }.joined(separator: "\n")
  }
}
