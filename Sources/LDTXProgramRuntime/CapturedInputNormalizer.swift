// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import Foundation
import LDTXInternalProtocols
import LDTXVideoComposition
import LDTXVideoRendering
import Metal
import MetalPerformanceShaders

/// Serialized by the Program renderer. Admits only 8-bit NV12 (420v/420f) in BT.709 before
/// background removal or composition; every other layout or color declaration makes that input
/// unavailable. Accepted capture buffers are passed through unchanged, so the renderer applies any
/// range override itself. Capture buffers are never retagged in place.
@_spi(CaptureConversion) public final class CapturedInputNormalizer {
  enum Failure: Error, LocalizedError {
    case unsupportedFormat(OSType)
    case unsupportedMetadata(String)
    case inputCopyFailed

    var errorDescription: String? {
      switch self {
      case .unsupportedFormat(let value): "Unsupported captured pixel format: \(value)."
      case .unsupportedMetadata(let key): "Unsupported captured color metadata: \(key)."
      case .inputCopyFailed: "Could not prepare the captured buffer at the requested size."
      }
    }
  }

  private let device: MTLDevice
  private let buffers = OutputCanvasResourceManager(minimumBufferCount: 2)
  /// The last attached color space found equal to the one synthesized from its tags. Capture
  /// sessions attach the same space object to every frame, so synthesis runs once per change.
  private var acceptedSpace: (space: CFTypeRef, tags: [CFString: CFTypeRef])?
  private lazy var scaleQueue = device.makeCommandQueue()
  private static var bt709: [CFString: CFString] {
    [
      kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
      kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
      kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
    ]
  }

  public init(device: MTLDevice) { self.device = device }

  /// CLI capture must own its pixels independently of the capture callback and render at its
  /// requested canvas size. Applies the same input validation as the Program renderer.
  public func normalize(pixelBuffer: CVPixelBuffer, width: Int, height: Int) throws -> CVPixelBuffer
  {
    try normalize(
      CapturedVideoFrame(
        pixelBuffer: pixelBuffer, sourcePresentationTime: .zero,
        captureSessionID: UUID(), sequenceNumber: 0),
      outputSize: CGSize(width: width, height: height)
    ).pixelBuffer
  }

  /// Returns `frame` itself when no size is requested. `rangeOverride` is accepted for call-site
  /// compatibility only: the compositor applies it to the unchanged capture buffer.
  func normalize(
    _ frame: CapturedVideoFrame, rangeOverride: CameraInputColorRangeOverride = .unspecified,
    outputSize: CGSize? = nil
  ) throws -> CapturedVideoFrame {
    try validate(frame.pixelBuffer)
    guard let outputSize else { return frame }
    return CapturedVideoFrame(
      pixelBuffer: try scaled(
        frame.pixelBuffer, width: Int(outputSize.width), height: Int(outputSize.height)),
      sourcePresentationTime: frame.sourcePresentationTime,
      captureSessionID: frame.captureSessionID, sequenceNumber: frame.sequenceNumber)
  }

  /// Missing color tags count as BT.709. A SMPTE 240M transfer function is also read as BT.709:
  /// UVC cameras commonly declare it, and the curves differ by at most about two 8-bit code values
  /// in the shadows. Any other explicit non-709 tag, a color profile other than the one Core Video
  /// synthesizes from those tags, or Apple Log rejects the frame rather than converting it.
  func validate(_ buffer: CVPixelBuffer) throws {
    let format = CVPixelBufferGetPixelFormatType(buffer)
    guard
      format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
      CVPixelBufferGetPlaneCount(buffer) == 2
    else {
      throw Failure.unsupportedFormat(format)
    }
    for (key, expected) in Self.bt709 {
      guard let value = CVBufferCopyAttachment(buffer, key, nil) else { continue }
      guard CFGetTypeID(value) == CFStringGetTypeID(),
        CFEqual(value, expected)
          || (CFEqual(key, kCVImageBufferTransferFunctionKey)
            && CFEqual(value, kCVImageBufferTransferFunction_SMPTE_240M_1995))
      else {
        throw Failure.unsupportedMetadata("\(key)=\(value)")
      }
    }
    if let space = CVBufferCopyAttachment(buffer, kCVImageBufferCGColorSpaceKey, nil),
      !isSynthesizedFromTags(space, of: buffer)
    {
      throw Failure.unsupportedMetadata("\(kCVImageBufferCGColorSpaceKey)=\(space)")
    }
    for key in [kCVImageBufferICCProfileKey, kCVImageBufferLogTransferFunctionKey] {
      guard let value = CVBufferCopyAttachment(buffer, key, nil) else { continue }
      throw Failure.unsupportedMetadata("\(key)=\(value)")
    }
  }

  /// Core Video attaches a `CGColorSpace` that it synthesizes from the buffer's own primaries,
  /// transfer function and matrix tags (a QuickTime 'nclc' space). It carries nothing beyond those
  /// already-validated tags, so only such a space is allowed.
  private func isSynthesizedFromTags(_ space: CFTypeRef, of buffer: CVPixelBuffer) -> Bool {
    var tags: [CFString: CFTypeRef] = [:]
    for key in Self.bt709.keys {
      tags[key] = CVBufferCopyAttachment(buffer, key, nil)
    }
    if let acceptedSpace, acceptedSpace.space === space,
      acceptedSpace.tags.count == tags.count,
      tags.allSatisfy({ key, value in acceptedSpace.tags[key].map { CFEqual($0, value) } ?? false })
    {
      return true
    }
    guard let synthesized = CVImageBufferCreateColorSpaceFromAttachments(tags as CFDictionary),
      CFEqual(space, synthesized.takeRetainedValue())
    else { return false }
    acceptedSpace = (space, tags)
    return true
  }

  /// Bilinear-scales each plane into an owned buffer of the same format, so range is preserved and
  /// no color conversion happens.
  private func scaled(_ source: CVPixelBuffer, width: Int, height: Int) throws -> CVPixelBuffer {
    let output = try buffers.pixelBuffer(
      for: .init(width: width, height: height, pixelFormat: CVPixelBufferGetPixelFormatType(source))
    )
    guard let queue = scaleQueue, let commands = queue.makeCommandBuffer() else {
      throw Failure.inputCopyFailed
    }
    for (plane, pixelFormat) in [(0, MTLPixelFormat.r8Unorm), (1, .rg8Unorm)] {
      guard
        let input = IOSurfacePlaneTexture.make(
          pixelBuffer: source, plane: plane, pixelFormat: pixelFormat, device: device),
        let destination = IOSurfacePlaneTexture.make(
          pixelBuffer: output, plane: plane, pixelFormat: pixelFormat, device: device,
          usage: [.shaderRead, .shaderWrite])
      else { throw Failure.inputCopyFailed }
      // Extend edge pixels rather than blending in zeros outside the image.
      let scale = MPSImageBilinearScale(device: device)
      scale.edgeMode = .clamp
      scale.encode(commandBuffer: commands, sourceTexture: input, destinationTexture: destination)
    }
    commands.commit()
    commands.waitUntilCompleted()
    withExtendedLifetime((source, output)) {}
    guard commands.status == .completed else { throw Failure.inputCopyFailed }
    CVBufferRemoveAllAttachments(output)
    CVBufferSetAttachments(output, Self.bt709 as CFDictionary, .shouldPropagate)
    return output
  }
}
