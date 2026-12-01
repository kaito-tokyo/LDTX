// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import Foundation
import IOSurface
import Metal

/// Luma (`r8Uint`) and chroma (`rg8Uint`) Metal views of a bi-planar 8-bit 4:2:0 pixel buffer.
///
/// The textures are created directly on the buffer's IOSurface instead of through a
/// `CVMetalTextureCache`. The cache keys its backings by a parameter block that includes
/// uninitialized padding, so calls from varying threads can miss and add backings that are never
/// reclaimed for pooled buffers; every later lookup then scans the grown list. Direct creation
/// costs a few microseconds per frame and holds nothing between frames.
///
/// Each texture retains the IOSurface, not the pixel buffer. Callers keep the pixel buffer alive
/// until GPU work that reads the textures has completed, so a pool cannot reuse its surface early.
public struct NV12PlaneTextures {
  public enum Failure: Error, Equatable {
    case unsupportedPixelFormat(OSType)
    case missingIOSurface
    case textureCreationFailed(plane: Int)
  }

  public let luma: any MTLTexture
  public let chroma: any MTLTexture

  public init(pixelBuffer: CVPixelBuffer, device: any MTLDevice) throws {
    let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
    guard
      format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
      CVPixelBufferGetPlaneCount(pixelBuffer) == 2
    else {
      throw Failure.unsupportedPixelFormat(format)
    }
    guard let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else {
      throw Failure.missingIOSurface
    }
    luma = try Self.makeTexture(
      surface, device: device, pixelBuffer: pixelBuffer, pixelFormat: .r8Uint, plane: 0)
    chroma = try Self.makeTexture(
      surface, device: device, pixelBuffer: pixelBuffer, pixelFormat: .rg8Uint, plane: 1)
  }

  private static func makeTexture(
    _ surface: IOSurfaceRef, device: any MTLDevice, pixelBuffer: CVPixelBuffer,
    pixelFormat: MTLPixelFormat, plane: Int
  ) throws -> any MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: pixelFormat,
      width: CVPixelBufferGetWidthOfPlane(pixelBuffer, plane),
      height: CVPixelBufferGetHeightOfPlane(pixelBuffer, plane),
      mipmapped: false)
    descriptor.usage = .shaderRead
    descriptor.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: plane)
    else {
      throw Failure.textureCreationFailed(plane: plane)
    }
    return texture
  }
}
