// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Metal

enum RetainedOverlayTextureError: Error, Equatable {
  case colorTextureMustBeRGB565
  case colorTextureMustBeSampleable2D
  case alphaTextureMustBeR8
  case alphaTextureMustBeSampleable2D
  case textureSizeMismatch
  case textureDeviceMismatch
}

/// A retained standard-texture overlay ready for the NV12 compositor boundary, published by the
/// Clock, Dynamic Text and Web Widget renderers.
///
/// Color is always RGB565. Per-pixel alpha is represented separately and is
/// allocated only when the component needs it.
// @unchecked Sendable: Both stored properties are immutable `let`s, and the Metal textures are
// written only by the renderer before the `RetainedOverlayTexture` is published; afterwards they are
// only sampled.
final class RetainedOverlayTexture: @unchecked Sendable {
  let colorTexture: MTLTexture
  let alphaTexture: MTLTexture?

  init(colorTexture: MTLTexture, alphaTexture: MTLTexture? = nil) throws {
    guard colorTexture.pixelFormat == .b5g6r5Unorm else {
      throw RetainedOverlayTextureError.colorTextureMustBeRGB565
    }
    guard Self.isSampleable2D(colorTexture) else {
      throw RetainedOverlayTextureError.colorTextureMustBeSampleable2D
    }
    if let alphaTexture {
      guard alphaTexture.pixelFormat == .r8Unorm else {
        throw RetainedOverlayTextureError.alphaTextureMustBeR8
      }
      guard Self.isSampleable2D(alphaTexture) else {
        throw RetainedOverlayTextureError.alphaTextureMustBeSampleable2D
      }
      guard alphaTexture.width == colorTexture.width,
        alphaTexture.height == colorTexture.height
      else {
        throw RetainedOverlayTextureError.textureSizeMismatch
      }
      guard alphaTexture.device.registryID == colorTexture.device.registryID else {
        throw RetainedOverlayTextureError.textureDeviceMismatch
      }
    }
    self.colorTexture = colorTexture
    self.alphaTexture = alphaTexture
  }

  private static func isSampleable2D(_ texture: MTLTexture) -> Bool {
    texture.textureType == .type2D
      && texture.sampleCount == 1
      && (texture.usage == .unknown || texture.usage.contains(.shaderRead))
  }
}
