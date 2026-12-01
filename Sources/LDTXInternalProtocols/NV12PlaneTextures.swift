// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import Foundation
import IOSurface
import Metal

/// Metal views of one plane of an IOSurface-backed pixel buffer, created directly on the surface.
///
/// LDTX does not use `CVMetalTextureCache` for frame buffers. The cache keys its backings by a
/// parameter block that includes uninitialized padding, so calls from varying threads can miss and
/// add backings that are never reclaimed for pooled buffers; every later lookup then scans the
/// grown list. Direct creation costs a few microseconds per frame and holds nothing between frames.
///
/// The texture retains the IOSurface, not the pixel buffer. Callers keep the pixel buffer alive
/// until GPU work that uses the texture has completed, so a pool cannot reuse its surface early.
public enum IOSurfacePlaneTexture {
  /// Returns `nil` when the buffer has no IOSurface or Metal cannot view the plane in `pixelFormat`.
  public static func make(
    pixelBuffer: CVPixelBuffer,
    plane: Int,
    pixelFormat: MTLPixelFormat,
    device: any MTLDevice,
    usage: MTLTextureUsage = .shaderRead
  ) -> (any MTLTexture)? {
    guard let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else {
      return nil
    }
    return make(
      surface: surface, pixelBuffer: pixelBuffer, plane: plane, pixelFormat: pixelFormat,
      device: device, usage: usage)
  }

  static func make(
    surface: IOSurfaceRef,
    pixelBuffer: CVPixelBuffer,
    plane: Int,
    pixelFormat: MTLPixelFormat,
    device: any MTLDevice,
    usage: MTLTextureUsage
  ) -> (any MTLTexture)? {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: pixelFormat,
      width: CVPixelBufferGetWidthOfPlane(pixelBuffer, plane),
      height: CVPixelBufferGetHeightOfPlane(pixelBuffer, plane),
      mipmapped: false)
    descriptor.usage = usage
    descriptor.storageMode = .shared
    return device.makeTexture(descriptor: descriptor, iosurface: surface, plane: plane)
  }
}

/// Luma (`r8Uint` or `r8Unorm`) and chroma (`rg8Uint` or `rg8Unorm`) Metal views of a bi-planar 8-bit 4:2:0 pixel buffer.
///
/// Both textures are created by ``IOSurfacePlaneTexture`` and share its lifetime rule: callers keep
/// the pixel buffer alive until GPU work that uses the textures has completed.
public struct NV12PlaneTextures {
  public enum Failure: Error, Equatable {
    case unsupportedPixelFormat(OSType)
    case missingIOSurface
    case textureCreationFailed(plane: Int)
  }

  public let luma: any MTLTexture
  public let chroma: any MTLTexture

  /// Pass `[.shaderRead, .shaderWrite]` as `usage` for a render target. With `normalized`, the
  /// planes are viewed as `r8Unorm` and `rg8Unorm`, which a hardware sampler can filter.
  public init(
    pixelBuffer: CVPixelBuffer, device: any MTLDevice, usage: MTLTextureUsage = .shaderRead,
    normalized: Bool = false
  ) throws {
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
    guard
      let luma = IOSurfacePlaneTexture.make(
        surface: surface, pixelBuffer: pixelBuffer, plane: 0,
        pixelFormat: normalized ? .r8Unorm : .r8Uint,
        device: device, usage: usage)
    else {
      throw Failure.textureCreationFailed(plane: 0)
    }
    guard
      let chroma = IOSurfacePlaneTexture.make(
        surface: surface, pixelBuffer: pixelBuffer, plane: 1,
        pixelFormat: normalized ? .rg8Unorm : .rg8Uint,
        device: device, usage: usage)
    else {
      throw Failure.textureCreationFailed(plane: 1)
    }
    self.luma = luma
    self.chroma = chroma
  }
}
