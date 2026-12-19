// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreML
import CoreVideo
import Darwin
import Foundation
import LDTXInternalProtocols
import Metal
import OSLog
import os

public enum MediaPipeSelfieSegmentationModelError: Error, LocalizedError {
  case allocationFailed
  case shaderFunctionMissing(String)

  public var errorDescription: String? {
    switch self {
    case .allocationFailed:
      "MediaPipe Selfie Segmentation buffer allocation failed."
    case .shaderFunctionMissing(let name):
      "MediaPipe Selfie Segmentation shader function was not found: \(name)."
    }
  }
}

public final class BackgroundRemovalInferenceGate {
  /// Default normalized aggregate luma difference required in a motion cell.
  public static let defaultMotionThreshold = 0.04
  fileprivate static let motionGridWidth = 64
  fileprivate static let motionGridHeight = 36
  fileprivate static let spatialWindowLength = 4
  fileprivate static let signpostLog = OSLog(
    subsystem: "tokyo.kaito.ldtx",
    category: "PointsOfInterest"
  )

  private let metalGate: MetalBackgroundRemovalInferenceGate?

  /// Creates a gate. Pass a zero threshold to run inference for every frame.
  public init(
    metalDevice: MTLDevice? = nil,
    motionThreshold: Double =
      BackgroundRemovalInferenceGate.defaultMotionThreshold
  ) {
    let clampedThreshold = min(max(motionThreshold, 0), 1)
    if let metalDevice {
      do {
        metalGate = try MetalBackgroundRemovalInferenceGate(
          device: metalDevice,
          motionThreshold: clampedThreshold
        )
      } catch {
        // Without the motion gate every frame runs inference: correct, but costlier.
        backgroundRemovalLogger.error(
          "Background removal motion gate is unavailable; inferring every frame error=\(error.localizedDescription, privacy: .public)"
        )
        metalGate = nil
      }
    } else {
      metalGate = nil
    }
  }

  /// Consumes the previous asynchronous motion result and submits this frame for evaluation.
  public func shouldRunInference(
    lumaTexture: MTLTexture?,
    force: Bool = false
  ) -> Bool {
    if let metalGate, let lumaTexture {
      return metalGate.shouldRunInference(
        lumaTexture: lumaTexture,
        force: force
      )
    }
    metalGate?.reset()
    return true
  }

  public func reset() {
    metalGate?.reset()
  }

  var isEvaluationPending: Bool {
    metalGate?.isEvaluationPending ?? false
  }
}

public final class MediaPipeSelfieSegmentationModel {
  fileprivate static let inputWidth = 256
  fileprivate static let inputHeight = 144
  fileprivate static let outputElementCount = inputWidth * inputHeight
  /// The size of the refined mask that `renderForegroundMaskTexture` writes.
  public static let maskWidth = inputWidth
  public static let maskHeight = inputHeight
  private static let modelLoadingLock = NSLock()
  fileprivate static let signpostLog = OSLog(
    subsystem: "tokyo.kaito.ldtx",
    category: "PointsOfInterest"
  )

  private let model: MLModel
  private let inputArray: MLMultiArray
  private let rawMaskBacking: MLMultiArray
  private let predictionOptions: MLPredictionOptions
  private let maskRefiner = BackgroundRemovalMaskRefiner(width: inputWidth, height: inputHeight)
  private var predictionFailures = BackgroundRemovalFailureRun()
  private let inputBuffer: MTLBuffer
  private let inputPreprocessor: MediaPipeSelfieSegmentationInputPreprocessor

  public init(
    modelURL: URL,
    sourceWidth: Int? = nil,
    sourceHeight: Int? = nil,
    metalDevice: MTLDevice
  ) throws {
    model = try Self.modelLoadingLock.withLock {
      try Self.makeModel(at: modelURL, configuration: Self.makeModelConfiguration())
    }
    let inputStorage = try Self.makeMetalBackedInputArray(device: metalDevice)
    inputArray = inputStorage.array
    inputBuffer = inputStorage.buffer
    inputPreprocessor = try MediaPipeSelfieSegmentationInputPreprocessor(
      device: metalDevice,
      inputBuffer: inputStorage.buffer,
      inputWidth: Self.inputWidth,
      inputHeight: Self.inputHeight
    )
    rawMaskBacking = try Self.makeRawMaskBacking()
    let predictionOptions = MLPredictionOptions()
    predictionOptions.outputBackings = [
      "alphas": rawMaskBacking
    ]
    self.predictionOptions = predictionOptions
  }

  /// Runs the model on the planes of `source`, already viewed as textures, and writes its
  /// refined mask (see `BackgroundRemovalMaskRefiner`) to `maskTexture`, an `.r8Unorm` texture
  /// of `maskWidth` x `maskHeight`.
  public func renderForegroundMaskTexture(
    _ source: CVPixelBuffer,
    lumaTexture: MTLTexture,
    chromaTexture: MTLTexture,
    to maskTexture: MTLTexture
  ) -> Bool {
    guard CVPixelBufferGetPlaneCount(source) == 2,
      Self.isForegroundMaskTexture(maskTexture)
    else {
      return false
    }
    let signpostID = OSSignpostID(log: Self.signpostLog)
    os_signpost(
      .begin,
      log: Self.signpostLog,
      name: "Background Removal Raw Mask",
      signpostID: signpostID,
      "sourceWidth=%{public}d sourceHeight=%{public}d",
      CVPixelBufferGetWidth(source),
      CVPixelBufferGetHeight(source)
    )
    defer {
      os_signpost(
        .end,
        log: Self.signpostLog,
        name: "Background Removal Raw Mask",
        signpostID: signpostID
      )
    }

    guard
      inputPreprocessor.fillInputArray(
        lumaTexture: lumaTexture,
        chromaTexture: chromaTexture,
        sourcePixelFormat: CVPixelBufferGetPixelFormatType(source)
      )
    else {
      return false
    }

    return renderPrediction(to: maskTexture)
  }

  private static func isForegroundMaskTexture(_ texture: MTLTexture) -> Bool {
    texture.pixelFormat == .r8Unorm
      && texture.width == maskWidth
      && texture.height == maskHeight
  }

  private func renderPrediction(to maskTexture: MTLTexture) -> Bool {
    guard let prediction = predictSegmentation(),
      let rawMask = prediction.rawMask,
      rawMask.dataType == .float16,
      rawMask.count >= Self.outputElementCount
    else {
      return false
    }

    let maskIndex = SingleChannelMaskIndex(mask: rawMask)
    maskRefiner.refine(
      probability: UnsafePointer(rawMask.dataPointer.assumingMemoryBound(to: Float16.self)),
      yStride: maskIndex.yStride,
      xStride: maskIndex.xStride
    )
    maskRefiner.share.withUnsafeBytes { share in
      maskTexture.replace(
        region: MTLRegionMake2D(0, 0, Self.maskWidth, Self.maskHeight),
        mipmapLevel: 0,
        withBytes: share.baseAddress!,
        bytesPerRow: Self.maskWidth
      )
    }
    return true
  }

  private func predictSegmentation() -> SegmentationPrediction? {
    let signpostID = OSSignpostID(log: Self.signpostLog)
    os_signpost(
      .begin, log: Self.signpostLog, name: "Background Removal Prediction", signpostID: signpostID)
    defer {
      os_signpost(
        .end, log: Self.signpostLog, name: "Background Removal Prediction", signpostID: signpostID)
    }
    do {
      let input = try MLDictionaryFeatureProvider(dictionary: [
        "pixel_values": MLFeatureValue(multiArray: inputArray)
      ])
      let output = try model.prediction(from: input, options: predictionOptions)
      predictionFailures.succeed()
      return SegmentationPrediction(
        rawMask: output.featureValue(for: "alphas")?.multiArrayValue
      )
    } catch {
      predictionFailures.fail {
        backgroundRemovalLogger.error(
          "Background removal prediction failed error=\(error.localizedDescription, privacy: .public)"
        )
      }
      return nil
    }
  }

  private static func makeModel(at modelURL: URL, configuration: MLModelConfiguration) throws
    -> MLModel
  {
    if modelURL.pathExtension == "mlmodelc" {
      return try MLModel(contentsOf: modelURL, configuration: configuration)
    }
    let compiledURL = try MLModel.compileModel(at: modelURL)
    return try MLModel(contentsOf: compiledURL, configuration: configuration)
  }

  private static func makeModelConfiguration() -> MLModelConfiguration {
    let configuration = MLModelConfiguration()
    configuration.computeUnits = .cpuAndGPU
    return configuration
  }

  private static func makeMetalBackedInputArray(
    device: MTLDevice
  ) throws -> (array: MLMultiArray, buffer: MTLBuffer) {
    let shape = [1, 3, inputHeight, inputWidth].map(NSNumber.init(value:))
    let strides = [3 * inputHeight * inputWidth, inputHeight * inputWidth, inputWidth, 1].map(
      NSNumber.init(value:)
    )
    let byteCount = 3 * inputHeight * inputWidth * MemoryLayout<Float16>.stride
    guard let buffer = device.makeBuffer(length: byteCount, options: [.storageModeShared]) else {
      throw MediaPipeSelfieSegmentationModelError.allocationFailed
    }
    let array = try MLMultiArray(
      dataPointer: buffer.contents(),
      shape: shape,
      dataType: .float16,
      strides: strides,
      deallocator: { _ in }
    )
    return (array, buffer)
  }

  private static func makeRawMaskBacking() throws -> MLMultiArray {
    let shape = [1, 1, inputHeight, inputWidth].map(NSNumber.init(value:))
    let strides = [inputHeight * inputWidth, inputHeight * inputWidth, inputWidth, 1].map(
      NSNumber.init(value:))
    let byteCount = outputElementCount * MemoryLayout<Float16>.stride
    let alignment = max(MemoryLayout<Float16>.alignment, Int(getpagesize()))
    var pointer: UnsafeMutableRawPointer?
    guard posix_memalign(&pointer, alignment, byteCount) == 0,
      let pointer
    else {
      throw MediaPipeSelfieSegmentationModelError.allocationFailed
    }

    do {
      return try MLMultiArray(
        dataPointer: pointer,
        shape: shape,
        dataType: .float16,
        strides: strides,
        deallocator: { pointer in
          free(pointer)
        }
      )
    } catch {
      free(pointer)
      throw error
    }
  }

}

private struct SegmentationPrediction {
  var rawMask: MLMultiArray?
}

private final class MetalBackgroundRemovalInferenceGate {
  private struct DecisionState {
    var isEvaluationInFlight = false
    var isInferenceRequested = false
    var generation: UInt64 = 0
    var referenceAggregateBufferIndex: Int?
    var nextAggregateBufferIndex = 0
  }

  private struct SchedulingState: Sendable {
    let shouldRunInference: Bool
    let generation: UInt64?
  }

  private struct AggregateBufferSelection: Sendable {
    let referenceIndex: Int?
    let writeIndex: Int
  }

  private struct SpatialAggregateParameters {
    var gridWidth: UInt32
    var gridHeight: UInt32
    var threshold: Float
    var canCompare: UInt32
  }

  private struct SpatialSupportParameters {
    var gridWidth: UInt32
    var gridHeight: UInt32
    var windowWidth: UInt32
    var windowHeight: UInt32
    var requiredChangedCellCount: UInt32
  }

  private let device: MTLDevice
  private let motionThreshold: Float
  private let commandQueue: MTLCommandQueue
  private let spatialAggregatePipelineState: MTLComputePipelineState
  private let spatialSupportPipelineState: MTLComputePipelineState
  private let aggregateThreadsPerThreadgroup: MTLSize
  private let aggregateSimdgroupsPerThreadgroup: Int
  private let spatialThreadsPerThreadgroup: MTLSize
  private let decisionState = OSAllocatedUnfairLock(initialState: DecisionState())

  private var aggregateBuffers: [MTLBuffer] = []
  private var changedCellsBuffer: MTLBuffer?
  private var decisionBuffer: MTLBuffer?
  private var resourceWidth = 0
  private var resourceHeight = 0
  private var gridWidth = 0
  private var gridHeight = 0

  init(device: MTLDevice, motionThreshold: Double) throws {
    self.device = device
    self.motionThreshold = Float(motionThreshold)
    guard let commandQueue = device.makeCommandQueue() else {
      throw MediaPipeSelfieSegmentationModelError.allocationFailed
    }
    let library = try MetalBundleLibrary.make(
      device: device, bundleOf: MediaPipeSelfieSegmentationModel.self)
    guard
      let spatialAggregateFunction = library.makeFunction(
        name: "backgroundRemovalSpatialAggregateKernel"
      )
    else {
      throw MediaPipeSelfieSegmentationModelError.shaderFunctionMissing(
        "backgroundRemovalSpatialAggregateKernel"
      )
    }
    guard
      let spatialSupportFunction = library.makeFunction(
        name: "backgroundRemovalSpatialSupportKernel"
      )
    else {
      throw MediaPipeSelfieSegmentationModelError.shaderFunctionMissing(
        "backgroundRemovalSpatialSupportKernel"
      )
    }
    self.commandQueue = commandQueue
    spatialAggregatePipelineState = try device.makeComputePipelineState(
      function: spatialAggregateFunction
    )
    spatialSupportPipelineState = try device.makeComputePipelineState(
      function: spatialSupportFunction
    )
    let executionWidth = max(1, spatialAggregatePipelineState.threadExecutionWidth)
    aggregateSimdgroupsPerThreadgroup = max(
      1,
      min(4, spatialAggregatePipelineState.maxTotalThreadsPerThreadgroup / executionWidth)
    )
    aggregateThreadsPerThreadgroup = MTLSize(
      width: executionWidth * aggregateSimdgroupsPerThreadgroup,
      height: 1,
      depth: 1
    )
    spatialThreadsPerThreadgroup = Self.makeThreadsPerThreadgroup(
      for: spatialSupportPipelineState,
      maximumWidth: 256
    )
  }

  func shouldRunInference(
    lumaTexture: MTLTexture,
    force: Bool = false
  ) -> Bool {
    guard
      let schedulingState = decisionState.withLockIfAvailable({ state in
        let shouldRunInference = force || state.isInferenceRequested
        state.isInferenceRequested = false
        guard !state.isEvaluationInFlight else {
          return SchedulingState(
            shouldRunInference: shouldRunInference,
            generation: nil
          )
        }
        state.isEvaluationInFlight = true
        return SchedulingState(
          shouldRunInference: shouldRunInference,
          generation: state.generation
        )
      })
    else {
      return force
    }
    guard let generation = schedulingState.generation else {
      return schedulingState.shouldRunInference
    }

    let signpostID = OSSignpostID(log: BackgroundRemovalInferenceGate.signpostLog)
    os_signpost(
      .begin,
      log: BackgroundRemovalInferenceGate.signpostLog,
      name: "Background Removal Gate Metal",
      signpostID: signpostID,
      "force=%{public}d width=%{public}d height=%{public}d",
      force ? 1 : 0,
      lumaTexture.width,
      lumaTexture.height
    )
    guard lumaTexture.pixelFormat == .r8Uint else {
      failEvaluation(generation: generation, signpostID: signpostID)
      return true
    }

    let nextGridWidth = min(BackgroundRemovalInferenceGate.motionGridWidth, lumaTexture.width)
    let nextGridHeight = min(BackgroundRemovalInferenceGate.motionGridHeight, lumaTexture.height)
    guard
      ensureResources(
        width: lumaTexture.width,
        height: lumaTexture.height,
        gridWidth: nextGridWidth,
        gridHeight: nextGridHeight,
        generation: generation
      )
    else {
      failEvaluation(generation: generation, signpostID: signpostID)
      return true
    }
    guard let bufferSelection = reserveAggregateBuffer(generation: generation),
      let changedCellsBuffer,
      let decisionBuffer,
      let commandBuffer = commandQueue.makeCommandBuffer()
    else {
      failEvaluation(generation: generation, signpostID: signpostID)
      return true
    }
    let currentAggregateBuffer = aggregateBuffers[bufferSelection.writeIndex]
    let referenceAggregateBuffer =
      bufferSelection.referenceIndex.map { aggregateBuffers[$0] }
      ?? currentAggregateBuffer
    let canCompare = bufferSelection.referenceIndex != nil && !force

    decisionBuffer.contents().bindMemory(to: UInt32.self, capacity: 1).pointee = 0

    guard
      encodeMotionDecision(
        commandBuffer: commandBuffer,
        lumaTexture: lumaTexture,
        currentAggregateBuffer: currentAggregateBuffer,
        referenceAggregateBuffer: referenceAggregateBuffer,
        changedCellsBuffer: changedCellsBuffer,
        decisionBuffer: decisionBuffer,
        gridWidth: nextGridWidth,
        gridHeight: nextGridHeight,
        canCompare: canCompare
      )
    else {
      failEvaluation(generation: generation, signpostID: signpostID)
      return true
    }
    let decisionState = decisionState
    let decisionAddress = UInt(bitPattern: decisionBuffer.contents())
    commandBuffer.addCompletedHandler { commandBuffer in
      let didComplete = commandBuffer.status == .completed
      let didDetectMotion =
        didComplete && canCompare
        && (UnsafeMutablePointer<UInt32>(bitPattern: decisionAddress)?.pointee ?? 0) != 0
      decisionState.withLock { state in
        guard state.generation == generation else {
          return
        }
        state.isEvaluationInFlight = false
        if !didComplete {
          state.isInferenceRequested = true
        } else if !canCompare || didDetectMotion {
          state.referenceAggregateBufferIndex = bufferSelection.writeIndex
          state.isInferenceRequested = state.isInferenceRequested || didDetectMotion
        }
      }
      os_signpost(
        .end,
        log: BackgroundRemovalInferenceGate.signpostLog,
        name: "Background Removal Gate Metal",
        signpostID: signpostID
      )
    }
    commandBuffer.commit()
    return schedulingState.shouldRunInference || !canCompare
  }

  func reset() {
    aggregateBuffers.removeAll(keepingCapacity: true)
    changedCellsBuffer = nil
    decisionBuffer = nil
    resourceWidth = 0
    resourceHeight = 0
    gridWidth = 0
    gridHeight = 0
    decisionState.withLock { state in
      state.generation &+= 1
      state.isEvaluationInFlight = false
      state.isInferenceRequested = true
      state.referenceAggregateBufferIndex = nil
      state.nextAggregateBufferIndex = 0
    }
  }

  var isEvaluationPending: Bool {
    decisionState.withLock { $0.isEvaluationInFlight }
  }

  private func failEvaluation(generation: UInt64, signpostID: OSSignpostID) {
    decisionState.withLock { state in
      guard state.generation == generation else {
        return
      }
      state.isEvaluationInFlight = false
      state.isInferenceRequested = true
    }
    os_signpost(
      .end,
      log: BackgroundRemovalInferenceGate.signpostLog,
      name: "Background Removal Gate Metal",
      signpostID: signpostID
    )
  }

  private func encodeMotionDecision(
    commandBuffer: MTLCommandBuffer,
    lumaTexture: MTLTexture,
    currentAggregateBuffer: MTLBuffer,
    referenceAggregateBuffer: MTLBuffer,
    changedCellsBuffer: MTLBuffer,
    decisionBuffer: MTLBuffer,
    gridWidth: Int,
    gridHeight: Int,
    canCompare: Bool
  ) -> Bool {
    guard let aggregateEncoder = commandBuffer.makeComputeCommandEncoder() else {
      return false
    }
    var aggregateParameters = SpatialAggregateParameters(
      gridWidth: UInt32(gridWidth),
      gridHeight: UInt32(gridHeight),
      threshold: motionThreshold,
      canCompare: canCompare ? 1 : 0
    )
    aggregateEncoder.setComputePipelineState(spatialAggregatePipelineState)
    aggregateEncoder.setTexture(lumaTexture, index: 0)
    aggregateEncoder.setBuffer(currentAggregateBuffer, offset: 0, index: 0)
    aggregateEncoder.setBuffer(referenceAggregateBuffer, offset: 0, index: 1)
    aggregateEncoder.setBuffer(changedCellsBuffer, offset: 0, index: 2)
    aggregateEncoder.setBytes(
      &aggregateParameters,
      length: MemoryLayout<SpatialAggregateParameters>.stride,
      index: 3
    )
    let cellCount = gridWidth * gridHeight
    let threadgroupCount =
      (cellCount + aggregateSimdgroupsPerThreadgroup - 1) / aggregateSimdgroupsPerThreadgroup
    aggregateEncoder.dispatchThreadgroups(
      MTLSize(width: threadgroupCount, height: 1, depth: 1),
      threadsPerThreadgroup: aggregateThreadsPerThreadgroup
    )
    aggregateEncoder.endEncoding()

    let windowWidth = min(BackgroundRemovalInferenceGate.spatialWindowLength, gridWidth)
    let windowHeight = min(BackgroundRemovalInferenceGate.spatialWindowLength, gridHeight)
    let windowGridWidth = gridWidth - windowWidth + 1
    let windowGridHeight = gridHeight - windowHeight + 1
    let windowCount = windowGridWidth * windowGridHeight
    var supportParameters = SpatialSupportParameters(
      gridWidth: UInt32(gridWidth),
      gridHeight: UInt32(gridHeight),
      windowWidth: UInt32(windowWidth),
      windowHeight: UInt32(windowHeight),
      requiredChangedCellCount: UInt32((windowWidth * windowHeight + 1) / 2)
    )
    guard let supportEncoder = commandBuffer.makeComputeCommandEncoder() else {
      return false
    }
    supportEncoder.setComputePipelineState(spatialSupportPipelineState)
    supportEncoder.setBuffer(changedCellsBuffer, offset: 0, index: 0)
    supportEncoder.setBuffer(decisionBuffer, offset: 0, index: 1)
    supportEncoder.setBytes(
      &supportParameters,
      length: MemoryLayout<SpatialSupportParameters>.stride,
      index: 2
    )
    supportEncoder.dispatchThreads(
      MTLSize(width: windowCount, height: 1, depth: 1),
      threadsPerThreadgroup: spatialThreadsPerThreadgroup
    )
    supportEncoder.endEncoding()
    return true
  }

  private func ensureResources(
    width: Int,
    height: Int,
    gridWidth: Int,
    gridHeight: Int,
    generation: UInt64
  ) -> Bool {
    if resourceWidth == width,
      resourceHeight == height,
      self.gridWidth == gridWidth,
      self.gridHeight == gridHeight,
      aggregateBuffers.count == 3,
      changedCellsBuffer != nil,
      decisionBuffer != nil
    {
      return true
    }

    let aggregateBufferLength = gridWidth * gridHeight * MemoryLayout<UInt32>.stride
    let aggregateBuffers = (0..<3).compactMap { _ in
      device.makeBuffer(length: aggregateBufferLength, options: [.storageModePrivate])
    }
    guard aggregateBuffers.count == 3,
      let changedCellsBuffer = device.makeBuffer(
        length: gridWidth * gridHeight * MemoryLayout<UInt8>.stride,
        options: [.storageModePrivate]
      ),
      let decisionBuffer = device.makeBuffer(
        length: MemoryLayout<UInt32>.stride,
        options: [.storageModeShared]
      )
    else {
      return false
    }
    self.aggregateBuffers = aggregateBuffers
    self.changedCellsBuffer = changedCellsBuffer
    self.decisionBuffer = decisionBuffer
    resourceWidth = width
    resourceHeight = height
    self.gridWidth = gridWidth
    self.gridHeight = gridHeight
    return decisionState.withLock { state in
      guard state.generation == generation, state.isEvaluationInFlight else {
        return false
      }
      state.referenceAggregateBufferIndex = nil
      state.nextAggregateBufferIndex = 0
      return true
    }
  }

  private func reserveAggregateBuffer(generation: UInt64) -> AggregateBufferSelection? {
    decisionState.withLock { state in
      guard state.generation == generation, state.isEvaluationInFlight else {
        return nil
      }
      let referenceIndex = state.referenceAggregateBufferIndex
      var writeIndex = state.nextAggregateBufferIndex
      if writeIndex == referenceIndex {
        writeIndex = (writeIndex + 1) % 3
      }
      state.nextAggregateBufferIndex = (writeIndex + 1) % 3
      return AggregateBufferSelection(
        referenceIndex: referenceIndex,
        writeIndex: writeIndex
      )
    }
  }

  private static func makeThreadsPerThreadgroup(
    for pipelineState: MTLComputePipelineState,
    maximumWidth: Int
  ) -> MTLSize {
    let executionWidth = max(1, pipelineState.threadExecutionWidth)
    let maximumPipelineWidth = max(executionWidth, pipelineState.maxTotalThreadsPerThreadgroup)
    let targetWidth = min(maximumWidth, maximumPipelineWidth)
    let width = max(executionWidth, (targetWidth / executionWidth) * executionWidth)
    return MTLSize(width: width, height: 1, depth: 1)
  }
}

private final class MediaPipeSelfieSegmentationInputPreprocessor {
  private static let videoRange: UInt32 = 0
  private static let fullRange: UInt32 = 1

  private let commandQueue: MTLCommandQueue
  private let inputBuffer: MTLBuffer
  private let inputWidth: Int
  private let inputHeight: Int
  private let redPipelineState: MTLComputePipelineState
  private let greenPipelineState: MTLComputePipelineState
  private let bluePipelineState: MTLComputePipelineState

  init(
    device: MTLDevice,
    inputBuffer: MTLBuffer,
    inputWidth: Int,
    inputHeight: Int
  ) throws {
    guard let commandQueue = device.makeCommandQueue() else {
      throw MediaPipeSelfieSegmentationModelError.allocationFailed
    }
    let library = try MetalBundleLibrary.make(
      device: device, bundleOf: MediaPipeSelfieSegmentationModel.self)
    self.commandQueue = commandQueue
    self.inputBuffer = inputBuffer
    self.inputWidth = inputWidth
    self.inputHeight = inputHeight
    redPipelineState = try Self.makePipelineState(
      named: "fillSelfieInputRedKernel",
      library: library,
      device: device
    )
    greenPipelineState = try Self.makePipelineState(
      named: "fillSelfieInputGreenKernel",
      library: library,
      device: device
    )
    bluePipelineState = try Self.makePipelineState(
      named: "fillSelfieInputBlueKernel",
      library: library,
      device: device
    )
  }

  func fillInputArray(
    lumaTexture: MTLTexture,
    chromaTexture: MTLTexture,
    sourcePixelFormat: OSType
  ) -> Bool {
    let signpostID = OSSignpostID(log: MediaPipeSelfieSegmentationModel.signpostLog)
    os_signpost(
      .begin,
      log: MediaPipeSelfieSegmentationModel.signpostLog,
      name: "Background Removal Preprocess",
      signpostID: signpostID,
      "lumaWidth=%{public}d lumaHeight=%{public}d",
      lumaTexture.width,
      lumaTexture.height
    )
    defer {
      os_signpost(
        .end,
        log: MediaPipeSelfieSegmentationModel.signpostLog,
        name: "Background Removal Preprocess",
        signpostID: signpostID
      )
    }
    guard lumaTexture.pixelFormat == .r8Uint,
      chromaTexture.pixelFormat == .rg8Uint,
      let colorRange = Self.colorRange(sourcePixelFormat: sourcePixelFormat),
      let commandBuffer = commandQueue.makeCommandBuffer(),
      let encoder = commandBuffer.makeComputeCommandEncoder()
    else {
      return false
    }

    encodeFill(
      pipelineState: redPipelineState,
      colorRange: colorRange,
      lumaTexture: lumaTexture,
      chromaTexture: chromaTexture,
      encoder: encoder
    )
    encodeFill(
      pipelineState: greenPipelineState,
      colorRange: colorRange,
      lumaTexture: lumaTexture,
      chromaTexture: chromaTexture,
      encoder: encoder
    )
    encodeFill(
      pipelineState: bluePipelineState,
      colorRange: colorRange,
      lumaTexture: lumaTexture,
      chromaTexture: chromaTexture,
      encoder: encoder
    )
    encoder.endEncoding()
    commandBuffer.commit()
    commandBuffer.waitUntilCompleted()
    return commandBuffer.status == .completed
  }

  private func encodeFill(
    pipelineState: MTLComputePipelineState,
    colorRange: UInt32,
    lumaTexture: MTLTexture,
    chromaTexture: MTLTexture,
    encoder: MTLComputeCommandEncoder
  ) {
    encoder.setComputePipelineState(pipelineState)
    encoder.setTexture(lumaTexture, index: 0)
    encoder.setTexture(chromaTexture, index: 1)
    encoder.setBuffer(inputBuffer, offset: 0, index: 0)
    var colorRange = colorRange
    encoder.setBytes(&colorRange, length: MemoryLayout<UInt32>.stride, index: 1)
    let threadsPerThreadgroup = threadsPerThreadgroup(for: pipelineState)
    encoder.dispatchThreads(
      MTLSize(width: inputWidth, height: inputHeight, depth: 1),
      threadsPerThreadgroup: threadsPerThreadgroup
    )
  }

  private func threadsPerThreadgroup(for pipelineState: MTLComputePipelineState) -> MTLSize {
    let width = pipelineState.threadExecutionWidth
    let height = max(1, pipelineState.maxTotalThreadsPerThreadgroup / width)
    return MTLSize(width: width, height: height, depth: 1)
  }

  private static func makePipelineState(
    named name: String,
    library: MTLLibrary,
    device: MTLDevice
  ) throws -> MTLComputePipelineState {
    guard let function = library.makeFunction(name: name) else {
      throw MediaPipeSelfieSegmentationModelError.shaderFunctionMissing(name)
    }
    return try device.makeComputePipelineState(function: function)
  }

  private static func colorRange(sourcePixelFormat: OSType) -> UInt32? {
    switch sourcePixelFormat {
    case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
      videoRange
    case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
      fullRange
    default:
      nil
    }
  }
}

private struct SingleChannelMaskIndex {
  let yStride: Int
  let xStride: Int

  init(mask: MLMultiArray) {
    yStride = Int(truncating: mask.strides[2])
    xStride = Int(truncating: mask.strides[3])
  }

  func offset(y: Int, x: Int) -> Int {
    y * yStride + x * xStride
  }
}
