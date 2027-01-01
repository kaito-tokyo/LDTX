// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import LDTXCorelibs
import simd

#if canImport(Metal)
  import Metal
#endif

public enum MetalVideoComponentCommand {
  case solidColor(SolidColorComponent)
  case linearGradient(LinearGradientComponent)
  case radialGradient(RadialGradientComponent)
  case conicGradient(ConicGradientComponent)
  case cameraInput(CameraInputComponent)
  #if canImport(Metal)
    case directScreen(DirectScreenComponent)
    case retainedTexture(RetainedTextureComponent)
  #endif
  case testPattern(TestPatternComponent)
}

public enum VideoFrameContentKind: Hashable, Sendable {
  case captured
  /// One texture pixel per Canvas pixel at unit layer scale.
  case screenCapture
  case dummy
}

public enum MetalVideoSource {
  #if canImport(Metal)
    /// An 8-bit 4:2:0 bi-planar frame. `lumaTexture` and `chromaTexture` are `r8Unorm` and
    /// `rg8Unorm` views of `pixelBuffer`'s planes, created once per frame and shared by every
    /// compositor that draws it.
    case nv12Textures(
      pixelBuffer: CVPixelBuffer,
      lumaTexture: MTLTexture,
      chromaTexture: MTLTexture,
      alphaTexture: MTLTexture?,
      alphaMaskKind: MetalVideoAlphaMaskKind?,
      contentKind: VideoFrameContentKind
    )
  #endif
}

#if canImport(Metal)
  /// A clipped, one-to-one copy. Origins are in luma pixels and share the NV12 grid.
  public struct DirectScreenComponent {
    public let source: MetalVideoSource
    public let sourceOrigin: SIMD2<UInt32>
    public let destinationRect: SIMD4<UInt32>

    public init?(
      source: MetalVideoSource, placement: InputDeviceComponent,
      canvasWidth: Int, canvasHeight: Int
    ) {
      guard case .nv12Textures(let buffer, let y, let uv, nil, nil, .screenCapture) = source,
        placement.destinationScaleX == 1, placement.destinationScaleY == 1,
        CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        y.pixelFormat == .r8Unorm, uv.pixelFormat == .rg8Unorm,
        y.width == uv.width * 2, y.height == uv.height * 2
      else { return nil }

      // Clip in integer pixels before converting to unsigned coordinates. An offscreen
      // origin advances the source by exactly the portion clipped from the destination.
      func axis(_ position: Float, _ before: Float, _ after: Float, _ size: Int, _ limit: Int)
        -> (source: UInt32, start: UInt32, end: UInt32)?
      {
        guard position.isFinite, before.isFinite, after.isFinite, limit > 0,
          position > -Float(size), position < Float(limit)
        else { return nil }
        // Permit only Float round-trip error from normalized coordinates.
        // Never snap a fractional crop or an odd position to the chroma grid.
        func aligned(_ pixels: Float) -> Int? {
          let nearest = pixels.rounded()
          guard abs(pixels - nearest) <= 2 * pixels.ulp,
            let value = Int(exactly: nearest), value.isMultiple(of: 2)
          else { return nil }
          return value
        }
        guard (0...100).contains(before), (0...100).contains(after),
          let offset = aligned(position),
          let leading = aligned(before * Float(size) / 100),
          let trailing = aligned(after * Float(size) / 100)
        else { return nil }
        let start = max(0, offset)
        let end = min(limit, offset + size - leading - trailing)
        guard end > start, end.isMultiple(of: 2) else { return nil }
        return (UInt32(leading + start - offset), UInt32(start), UInt32(end))
      }
      guard
        let x = axis(
          placement.destinationX, placement.sourceCropLeft,
          placement.sourceCropRight, y.width, canvasWidth),
        let v = axis(
          placement.destinationY, placement.sourceCropTop,
          placement.sourceCropBottom, y.height, canvasHeight)
      else { return nil }
      self.source = source
      sourceOrigin = [x.source, v.source]
      destinationRect = [x.start, v.start, x.end, v.end]
    }
  }

  extension MetalVideoSource {
    public var contentKind: VideoFrameContentKind {
      switch self {
      case .nv12Textures(_, _, _, _, _, let contentKind):
        contentKind
      }
    }

    public var hasAlphaMask: Bool {
      switch self {
      case .nv12Textures(_, _, _, let alphaTexture, _, _):
        alphaTexture != nil
      }
    }
  }
#endif

#if canImport(Metal)
  public enum MetalVideoAlphaMaskKind: Hashable, Sendable {
    /// Coverage in an `.r8Uint` texture, blended as it is.
    case oneComponent8
    /// The share of the foreground in a normalized one-channel texture of any size, such as
    /// `.r8Unorm`. It is sampled bilinearly at the frame size, and a pixel is drawn where the share
    /// is at least one half and removed elsewhere.
    case foregroundShare
  }
#endif

public struct SolidColorComponent {
  public var color: SIMD4<Float>
  public var destinationRect: SIMD4<UInt32>
  public var opacity: Float

  public init(
    color: SIMD4<Float>,
    destinationRect: SIMD4<UInt32>,
    opacity: Float = 1
  ) {
    self.color = color
    self.destinationRect = destinationRect
    self.opacity = opacity
  }
}

public struct LinearGradientComponent {
  public var start: SIMD2<Float>
  public var end: SIMD2<Float>
  public var startColor: SIMD4<Float>
  public var endColor: SIMD4<Float>
  public var destinationRect: SIMD4<UInt32>

  public init(
    start: SIMD2<Float>,
    end: SIMD2<Float>,
    startColor: SIMD4<Float>,
    endColor: SIMD4<Float>,
    destinationRect: SIMD4<UInt32>
  ) {
    self.start = start
    self.end = end
    self.startColor = startColor
    self.endColor = endColor
    self.destinationRect = destinationRect
  }
}

public struct RadialGradientComponent {
  public var center: SIMD2<Float>
  public var innerRadius: Float
  public var outerRadius: Float
  public var innerColor: SIMD4<Float>
  public var outerColor: SIMD4<Float>
  public var destinationRect: SIMD4<UInt32>
  public var destinationToSource: simd_float4x4
  public var opacity: Float

  public init(
    center: SIMD2<Float>,
    innerRadius: Float = 0,
    outerRadius: Float,
    innerColor: SIMD4<Float>,
    outerColor: SIMD4<Float>,
    destinationRect: SIMD4<UInt32>,
    destinationToSource: simd_float4x4 = matrix_identity_float4x4,
    opacity: Float = 1
  ) {
    self.center = center
    self.innerRadius = innerRadius
    self.outerRadius = outerRadius
    self.innerColor = innerColor
    self.outerColor = outerColor
    self.destinationRect = destinationRect
    self.destinationToSource = destinationToSource
    self.opacity = opacity
  }
}

public struct ConicGradientComponent {
  public var center: SIMD2<Float>
  public var startAngleRadians: Float
  public var startColor: SIMD4<Float>
  public var endColor: SIMD4<Float>
  public var destinationRect: SIMD4<UInt32>
  public var destinationToSource: simd_float4x4
  public var opacity: Float

  public init(
    center: SIMD2<Float>,
    startAngleRadians: Float = 0,
    startColor: SIMD4<Float>,
    endColor: SIMD4<Float>,
    destinationRect: SIMD4<UInt32>,
    destinationToSource: simd_float4x4 = matrix_identity_float4x4,
    opacity: Float = 1
  ) {
    self.center = center
    self.startAngleRadians = startAngleRadians
    self.startColor = startColor
    self.endColor = endColor
    self.destinationRect = destinationRect
    self.destinationToSource = destinationToSource
    self.opacity = opacity
  }
}

public struct CameraInputComponent {
  public var source: MetalVideoSource
  public var destinationRect: SIMD4<UInt32>
  public var sourceRect: SIMD4<Float>
  public var colorRangeOverride: CameraInputColorRangeOverride

  public init(
    source: MetalVideoSource,
    destinationRect: SIMD4<UInt32>,
    sourceRect: SIMD4<Float> = SIMD4<Float>(0, 0, 1, 1),
    colorRangeOverride: CameraInputColorRangeOverride = .unspecified
  ) {
    self.source = source
    self.destinationRect = destinationRect
    self.sourceRect = sourceRect
    self.colorRangeOverride = colorRangeOverride
  }
}

#if canImport(Metal)
  /// A retained standard-texture overlay sampled by the integer NV12 compositor.
  public struct RetainedTextureComponent {
    public var colorTexture: MTLTexture
    public var alphaTexture: MTLTexture?
    public var destinationRect: SIMD4<UInt32>
    public var sourceRect: SIMD4<Float>
    /// Kept alive while this component is in use, so a producer that recycles textures can tell
    /// that they are still being read.
    public var owner: AnyObject?

    public init(
      colorTexture: MTLTexture,
      alphaTexture: MTLTexture? = nil,
      destinationRect: SIMD4<UInt32>,
      sourceRect: SIMD4<Float> = SIMD4<Float>(0, 0, 1, 1),
      owner: AnyObject? = nil
    ) {
      self.colorTexture = colorTexture
      self.alphaTexture = alphaTexture
      self.destinationRect = destinationRect
      self.sourceRect = sourceRect
      self.owner = owner
    }
  }
#endif

public struct TestPatternComponent {
  public var timeSeconds: Float
  public var destinationRect: SIMD4<UInt32>

  public init(
    timeSeconds: Float,
    destinationRect: SIMD4<UInt32>
  ) {
    self.timeSeconds = timeSeconds
    self.destinationRect = destinationRect
  }
}
