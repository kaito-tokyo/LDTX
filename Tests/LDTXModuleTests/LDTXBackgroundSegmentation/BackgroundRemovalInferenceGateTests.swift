// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
@testable import LDTXBackgroundSegmentation
import LDTXInternalProtocols
import Metal
import Testing

@Suite(.tags(.hard))
struct BackgroundRemovalInferenceGateIntegrationTestSuite {
  private typealias PixelRegion = (x: Range<Int>, y: Range<Int>)

  @Test(
    "LUB-1010: Metal gate reuses stable frame and requests inference after large change",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func metalGateReusesStableFrameAndRequestsInferenceAfterLargeChange() async throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let gate = BackgroundRemovalInferenceGate(metalDevice: device)

    let first = try makePixelBuffer(width: 8, height: 8, luma: 32)
    let firstTexture = try makeLumaTexture(pixelBuffer: first, device: device)
    expectTrue(gate.shouldRunInference(lumaTexture: firstTexture))
    try await waitForEvaluation(of: gate)

    let second = try makePixelBuffer(width: 8, height: 8, luma: 32)
    let secondTexture = try makeLumaTexture(pixelBuffer: second, device: device)
    expectTrue(!gate.shouldRunInference(lumaTexture: secondTexture))
    try await waitForEvaluation(of: gate)

    let third = try makePixelBuffer(width: 8, height: 8, luma: 200)
    let thirdTexture = try makeLumaTexture(pixelBuffer: third, device: device)
    expectTrue(!gate.shouldRunInference(lumaTexture: thirdTexture))
    try await waitForEvaluation(of: gate)

    expectTrue(gate.shouldRunInference(lumaTexture: thirdTexture))
  }

  @Test(
    "LUB-1010: Metal gate requires spatial support",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func metalGateRequiresSpatialSupport() async throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let insufficientChange = Array(spatialWindowCoordinates.prefix(7))
    let insufficientDecision = try await metalDecision(
      device: device,
      changedCoordinates: insufficientChange
    )
    let supportedDecision = try await metalDecision(
      device: device,
      changedCoordinates: spatialWindowCoordinates
    )
    expectTrue(!insufficientDecision)
    expectTrue(supportedDecision)
  }

  @Test(
    "LUB-1010: Metal gate spatially aggregates within cells",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func metalGateSpatiallyAggregatesWithinCells() async throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let sparseCoordinates = spatialWindowCoordinates.map { coordinate in
      (x: coordinate.x * 30, y: coordinate.y * 30)
    }
    let sparseDecision = try await metalDecision(
      device: device,
      width: 1_920,
      height: 1_080,
      changedCoordinates: sparseCoordinates
    )
    expectTrue(!sparseDecision)

    let changedRegions: [PixelRegion] = spatialWindowCoordinates.map { coordinate in
      (
        x: (coordinate.x * 30)..<((coordinate.x + 1) * 30),
        y: (coordinate.y * 30)..<((coordinate.y + 1) * 30)
      )
    }
    let regionDecision = try await metalDecision(
      device: device,
      width: 1_920,
      height: 1_080,
      changedRegions: changedRegions
    )
    expectTrue(regionDecision)
  }

  @Test(
    "LUB-1010: Metal gate keeps reference until spatial support is detected",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func metalGateKeepsReferenceUntilSpatialSupportIsDetected() async throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let gate = BackgroundRemovalInferenceGate(metalDevice: device)

    for (index, luma) in [UInt8(32), 38, 44].enumerated() {
      let pixelBuffer = try makePixelBuffer(width: 64, height: 36, luma: luma)
      let texture = try makeLumaTexture(
        pixelBuffer: pixelBuffer,
        device: device
      )
      expectEqual(gate.shouldRunInference(lumaTexture: texture), (index == 0))
      try await waitForEvaluation(of: gate)
    }

    let stable = try makePixelBuffer(width: 64, height: 36, luma: 44)
    let stableTexture = try makeLumaTexture(pixelBuffer: stable, device: device)
    expectTrue(gate.shouldRunInference(lumaTexture: stableTexture))
  }

  private var spatialWindowCoordinates: [(x: Int, y: Int)] {
    [
      (10, 10), (11, 10), (12, 10), (13, 10),
      (10, 11), (11, 11), (12, 11), (13, 11),
    ]
  }

  private func metalDecision(
    device: MTLDevice,
    width: Int = 64,
    height: Int = 36,
    changedCoordinates: [(x: Int, y: Int)] = [],
    changedRegions: [PixelRegion] = []
  ) async throws -> Bool {
    let gate = BackgroundRemovalInferenceGate(metalDevice: device)
    let first = try makePixelBuffer(width: width, height: height, luma: 32)
    let firstTexture = try makeLumaTexture(pixelBuffer: first, device: device)
    expectTrue(gate.shouldRunInference(lumaTexture: firstTexture))
    try await waitForEvaluation(of: gate)
    let second = try makePixelBuffer(
      width: width,
      height: height,
      luma: 32,
      changedCoordinates: changedCoordinates,
      changedRegions: changedRegions
    )
    let secondTexture = try makeLumaTexture(pixelBuffer: second, device: device)
    expectTrue(!gate.shouldRunInference(lumaTexture: secondTexture))
    try await waitForEvaluation(of: gate)
    return gate.shouldRunInference(lumaTexture: secondTexture)
  }

  private func waitForEvaluation(
    of gate: BackgroundRemovalInferenceGate,
    timeout: Duration = .seconds(1)
  ) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while gate.isEvaluationPending {
      guard clock.now < deadline else {
        Issue.record("Timed out waiting for the Metal gate evaluation.")
        return
      }
      try await Task.sleep(for: .milliseconds(1))
    }
  }

  private func makePixelBuffer(
    width: Int,
    height: Int,
    luma: UInt8,
    changedCoordinates: [(x: Int, y: Int)] = [],
    changedRegions: [PixelRegion] = []
  ) throws -> CVPixelBuffer {
    let attributes: [CFString: Any] = [
      kCVPixelBufferMetalCompatibilityKey: true,
      kCVPixelBufferIOSurfacePropertiesKey: [:],
    ]
    var pixelBuffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(
      kCFAllocatorDefault,
      width,
      height,
      kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
      attributes as CFDictionary,
      &pixelBuffer
    )
    guard status == kCVReturnSuccess, let pixelBuffer else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }

    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer {
      CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
    }

    let lumaHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
    let lumaBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
    let lumaBaseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)!
    lumaBaseAddress.initializeMemory(
      as: UInt8.self,
      repeating: luma,
      count: lumaBytesPerRow * lumaHeight
    )
    let lumaBytes = lumaBaseAddress.assumingMemoryBound(to: UInt8.self)
    for coordinate in changedCoordinates {
      lumaBytes[coordinate.y * lumaBytesPerRow + coordinate.x] = 200
    }
    for region in changedRegions {
      for y in region.y {
        for x in region.x {
          lumaBytes[y * lumaBytesPerRow + x] = 200
        }
      }
    }

    let chromaHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
    let chromaBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
    let chromaBaseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)!
    chromaBaseAddress.initializeMemory(
      as: UInt8.self,
      repeating: 128,
      count: chromaBytesPerRow * chromaHeight
    )

    return pixelBuffer
  }

  /// Views the luma plane on its IOSurface as production does. Callers keep `pixelBuffer` alive
  /// while the gate may read the texture.
  private func makeLumaTexture(pixelBuffer: CVPixelBuffer, device: MTLDevice) throws -> MTLTexture {
    try NV12PlaneTextures(pixelBuffer: pixelBuffer, device: device).luma
  }
}
