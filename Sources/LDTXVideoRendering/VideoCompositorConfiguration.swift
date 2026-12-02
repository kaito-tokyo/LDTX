// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import Foundation

public struct VideoCompositorConfiguration: Equatable, Sendable {
  public var width: Int
  public var height: Int
  public var pixelBufferPoolMinimumBufferCount: Int

  public init(width: Int, height: Int, pixelBufferPoolMinimumBufferCount: Int = 24) {
    self.width = width
    self.height = height
    self.pixelBufferPoolMinimumBufferCount = pixelBufferPoolMinimumBufferCount
  }
}

public enum VideoCompositorError: Error, LocalizedError {
  case metalDeviceUnavailable
  case invalidConfiguration
  case shaderCompilationFailed(String)
  case pixelBufferPoolCreationFailed(CVReturn)
  case pixelBufferPoolPrewarmFailed(CVReturn)
  case outputPixelBufferCreationFailed(CVReturn)
  case unsupportedPixelBufferFormat(OSType)
  case textureCreationFailed
  case commandBufferCreationFailed
  case commandEncoderCreationFailed
  case renderFailed

  public var errorDescription: String? {
    switch self {
    case .metalDeviceUnavailable:
      "Metal is not available on this device."
    case .invalidConfiguration:
      "The Metal video compositor configuration is invalid."
    case .shaderCompilationFailed(let message):
      "The Metal video compositor shader could not be compiled: \(message)"
    case .pixelBufferPoolCreationFailed(let status):
      "CVPixelBufferPoolCreate failed with status \(status)."
    case .pixelBufferPoolPrewarmFailed(let status):
      "CVPixelBufferPool prewarm failed with status \(status)."
    case .outputPixelBufferCreationFailed(let status):
      "CVPixelBufferPoolCreatePixelBuffer failed with status \(status)."
    case .unsupportedPixelBufferFormat(let pixelFormat):
      "The pixel buffer format is unsupported: \(Self.fourCC(pixelFormat))."
    case .textureCreationFailed:
      "The output pixel buffer's planes could not be viewed as Metal textures."
    case .commandBufferCreationFailed:
      "The Metal command buffer could not be created."
    case .commandEncoderCreationFailed:
      "The Metal compute command encoder could not be created."
    case .renderFailed:
      "The Metal command buffer failed."
    }
  }

  private static func fourCC(_ value: OSType) -> String {
    let scalars = [
      UnicodeScalar((value >> 24) & 0xff),
      UnicodeScalar((value >> 16) & 0xff),
      UnicodeScalar((value >> 8) & 0xff),
      UnicodeScalar(value & 0xff),
    ]
    let string = scalars.compactMap { $0 }.map(String.init).joined()
    return string.isEmpty ? "\(value)" : "\(string)(\(value))"
  }
}
