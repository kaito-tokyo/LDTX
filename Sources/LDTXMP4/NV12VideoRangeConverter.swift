// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

@preconcurrency import CoreVideo
import Foundation
import VideoToolbox

/// Converts full-range BT.709 NV12 frames into pooled video-range BT.709 NV12 frames.
///
/// The H.264 stream must signal video range. VideoToolbox encodes a full-range buffer as a
/// full-range stream instead of converting it, so the encoder converts each frame first.
/// Only the range changes: luma maps 0...255 to 16...235 and chroma maps 0...255 to 16...240
/// around 128, with no matrix or primaries change.
// Not Sendable: used only on `H264VideoEncoder`'s serial queue.
final class NV12VideoRangeConverter {
  private static let bt709Attachments: [CFString: CFString] = [
    kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
    kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
    kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
  ]

  private let transferSession: VTPixelTransferSession
  private let pool: CVPixelBufferPool

  init(width: Int, height: Int) throws {
    var session: VTPixelTransferSession?
    let sessionStatus = VTPixelTransferSessionCreate(
      allocator: kCFAllocatorDefault, pixelTransferSessionOut: &session)
    guard sessionStatus == noErr, let session else {
      throw H264VideoEncoderError.videoToolbox(
        operation: "VTPixelTransferSessionCreate", status: sessionStatus)
    }
    for (key, value) in [
      (
        kVTPixelTransferPropertyKey_DestinationColorPrimaries,
        kCVImageBufferColorPrimaries_ITU_R_709_2
      ),
      (
        kVTPixelTransferPropertyKey_DestinationTransferFunction,
        kCVImageBufferTransferFunction_ITU_R_709_2
      ),
      (kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
    ] {
      let status = VTSessionSetProperty(session, key: key, value: value)
      guard status == noErr else {
        VTPixelTransferSessionInvalidate(session)
        throw H264VideoEncoderError.videoToolbox(
          operation: "VTSessionSetProperty(\(key))", status: status)
      }
    }

    var pool: CVPixelBufferPool?
    let poolStatus = CVPixelBufferPoolCreate(
      kCFAllocatorDefault,
      nil,
      [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferWidthKey: width,
        kCVPixelBufferHeightKey: height,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
      ] as CFDictionary,
      &pool)
    guard poolStatus == kCVReturnSuccess, let pool else {
      VTPixelTransferSessionInvalidate(session)
      throw H264VideoEncoderError.videoToolbox(
        operation: "CVPixelBufferPoolCreate", status: poolStatus)
    }
    transferSession = session
    self.pool = pool
  }

  deinit {
    VTPixelTransferSessionInvalidate(transferSession)
  }

  /// Returns a new video-range copy of `source`; `source` is not modified.
  func convert(_ source: CVPixelBuffer) throws -> CVPixelBuffer {
    // The compositor's buffers carry no color tags, and they are shared with other consumers,
    // so they are not tagged here. Between NV12 formats of the same untagged matrix the transfer
    // rescales each plane and does not round-trip through RGB; tests pin this with
    // out-of-gamut chroma that an RGB round trip would clip.
    var destination: CVPixelBuffer?
    let poolStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &destination)
    guard poolStatus == kCVReturnSuccess, let destination else {
      throw H264VideoEncoderError.videoToolbox(
        operation: "CVPixelBufferPoolCreatePixelBuffer", status: poolStatus)
    }
    CVBufferSetAttachments(
      destination, Self.bt709Attachments as CFDictionary, .shouldPropagate)
    let status = VTPixelTransferSessionTransferImage(
      transferSession, from: source, to: destination)
    guard status == noErr else {
      throw H264VideoEncoderError.videoToolbox(
        operation: "VTPixelTransferSessionTransferImage", status: status)
    }
    return destination
  }
}
