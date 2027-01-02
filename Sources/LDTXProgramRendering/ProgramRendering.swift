// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXVideoComposition
import simd

extension CompositeProgramDefinition {
  public func appendComponentCommands(
    to commands: inout [MetalVideoComponentCommand],
    worldWidth: Int,
    worldHeight: Int,
    outputWidth: Int,
    outputHeight: Int,
    source: MetalVideoSource? = nil,
    sourceForInputKey: (String) -> MetalVideoSource? = { _ in nil },
    colorRangeForInputKey: (String) -> CameraInputColorRangeOverride = { _ in .unspecified },
    destinationForStep: (CompositeProgramStep) -> InputDeviceDestination? = { _ in nil },
    retainedTextureForStep: (CompositeProgramStep) -> RetainedTextureComponent? = { _ in nil },
    sourceForImage: (URL) -> MetalVideoSource? = { _ in nil },
    timeSeconds: Float
  ) {
    commands.reserveCapacity(commands.count + steps.count)
    for step in steps.reversed() {
      var component = step.component
      if case .inputCameraDevice(var payload) = component,
        let destination = destinationForStep(step)
      {
        payload.destination = destination
        component = .inputCameraDevice(payload)
      }
      switch component {
      case .textOverlay, .webWidget:
        // Overlays draw only the retained texture their producer published.
        if let retainedTexture = retainedTextureForStep(step) {
          commands.append(.retainedTexture(retainedTexture))
          continue
        }
      default:
        break
      }
      let stepSource: MetalVideoSource? =
        if case .image(let payload) = component {
          // An Image draws only its own decoded image, never a camera frame.
          payload.imageURL.flatMap(sourceForImage)
        } else {
          sourceForInputKey(inputCameraDeviceMappingKey(for: step)) ?? source
        }
      component.appendComponentCommands(
        to: &commands,
        worldWidth: worldWidth,
        worldHeight: worldHeight,
        outputWidth: outputWidth,
        outputHeight: outputHeight,
        source: stepSource,
        colorRangeOverride: colorRangeForInputKey(inputCameraDeviceMappingKey(for: step)),
        timeSeconds: timeSeconds
      )
    }
  }
}

extension TextOverlayComponent {
  public func destinationRect(outputWidth: Int, outputHeight: Int) -> SIMD4<UInt32> {
    let width = UInt32(clamping: outputWidth)
    let height = UInt32(clamping: outputHeight)
    let x = destinationX.isFinite ? destinationX : 0
    let y = destinationY.isFinite ? destinationY : 0
    let destinationWidth = self.destinationWidth.isFinite ? self.destinationWidth : 0
    let destinationHeight = self.destinationHeight.isFinite ? self.destinationHeight : 0
    let x0 = clockPixelCoordinate(x, limit: width)
    let y0 = clockPixelCoordinate(y, limit: height)
    let x1 = clockPixelCoordinate(x + destinationWidth, limit: width)
    let y1 = clockPixelCoordinate(y + destinationHeight, limit: height)
    return SIMD4<UInt32>(
      min(x0, x1),
      min(y0, y1),
      max(x0, x1),
      max(y0, y1)
    )
  }

  private func clockPixelCoordinate(_ value: Float, limit: UInt32) -> UInt32 {
    let normalized = min(max(value, 0), 1)
    // Float(UInt32.max) rounds to 2^32. Convert through Int64 and use a
    // clamping integer conversion so malformed/extreme runtime dimensions
    // cannot trap while a Clock is being removed or synchronized.
    let scaled = Int64((normalized * Float(limit)).rounded(.down))
    return UInt32(clamping: scaled)
  }
}

extension ProgramComponent {
  public func appendComponentCommands(
    to commands: inout [MetalVideoComponentCommand],
    worldWidth: Int,
    worldHeight: Int,
    outputWidth: Int,
    outputHeight: Int,
    source: MetalVideoSource?,
    colorRangeOverride: CameraInputColorRangeOverride = .unspecified,
    timeSeconds: Float
  ) {
    switch self {
    case .fillSolidColor(let payload):
      commands.append(
        .solidColor(
          SolidColorComponent(
            color: payload.color,
            destinationRect: payload.clip.rect(
              worldWidth: worldWidth,
              worldHeight: worldHeight,
              outputWidth: outputWidth,
              outputHeight: outputHeight
            )
          )
        ))
    case .fillLinearGradient(let payload):
      commands.append(
        .linearGradient(
          LinearGradientComponent(
            start: payload.start,
            end: payload.end,
            startColor: payload.startColor,
            endColor: payload.endColor,
            destinationRect: payload.clip.rect(
              worldWidth: worldWidth,
              worldHeight: worldHeight,
              outputWidth: outputWidth,
              outputHeight: outputHeight
            )
          )
        ))
    case .fillRadialGradient(let payload):
      commands.append(
        .radialGradient(
          RadialGradientComponent(
            center: payload.center,
            innerRadius: payload.innerRadius,
            outerRadius: payload.outerRadius,
            innerColor: payload.innerColor,
            outerColor: payload.outerColor,
            destinationRect: payload.clip.rect(
              worldWidth: worldWidth,
              worldHeight: worldHeight,
              outputWidth: outputWidth,
              outputHeight: outputHeight
            )
          )
        ))
    case .fillConicGradient(let payload):
      commands.append(
        .conicGradient(
          ConicGradientComponent(
            center: payload.center,
            startAngleRadians: payload.startAngleRadians,
            startColor: payload.startColor,
            endColor: payload.endColor,
            destinationRect: payload.clip.rect(
              worldWidth: worldWidth,
              worldHeight: worldHeight,
              outputWidth: outputWidth,
              outputHeight: outputHeight
            )
          )
        ))
    case .inputCameraDevice(let payload):
      guard let source else {
        return
      }
      if source.contentKind == .dummy {
        commands.append(
          .solidColor(
            SolidColorComponent(
              color: SIMD4<Float>(0, 0, 0, source.hasAlphaMask ? 0 : 1),
              destinationRect: scaledPixelRect(
                payload.destinationRect(width: worldWidth, height: worldHeight),
                worldWidth: worldWidth,
                worldHeight: worldHeight,
                outputWidth: outputWidth,
                outputHeight: outputHeight
              )
            )))
        return
      }
      // Evaluate the effective placement for this Canvas and the current frame.
      if worldWidth == outputWidth, worldHeight == outputHeight,
        let direct = DirectScreenComponent(
          source: source, placement: payload,
          canvasWidth: outputWidth, canvasHeight: outputHeight)
      {
        commands.append(.directScreen(direct))
        return
      }
      let intrinsicSize: SIMD2<Float>?
      if case .nv12Textures(_, let luma, _, _, _, .screenCapture) = source {
        intrinsicSize = SIMD2(Float(luma.width), Float(luma.height))
      } else {
        intrinsicSize = nil
      }
      commands.append(
        .cameraInput(
          CameraInputComponent(
            source: source,
            destinationRect: scaledPixelRect(
              payload.destinationRect(
                width: worldWidth, height: worldHeight, intrinsicSize: intrinsicSize),
              worldWidth: worldWidth,
              worldHeight: worldHeight,
              outputWidth: outputWidth,
              outputHeight: outputHeight
            ),
            sourceRect: payload.sourceRect(
              width: worldWidth, height: worldHeight, intrinsicSize: intrinsicSize),
            colorRangeOverride: colorRangeOverride
          )
        ))
    case .textOverlay:
      // Clock commands are supplied by retainedTextureForStep after the
      // runtime has produced its first retained Metal texture. Until
      // then, preserve the underlying composition without stand-in pixels.
      break
    case .webWidget:
      // Web Widget commands are likewise supplied only by retainedTextureForStep.
      break
    case .image(let payload):
      // An Image draws nothing until its image has been decoded.
      guard let source, let sourceRect = payload.sourceRect(of: source, worldWidth, worldHeight)
      else { return }
      commands.append(
        .cameraInput(
          CameraInputComponent(
            source: source,
            destinationRect: scaledPixelRect(
              payload.placement.destinationRect(width: worldWidth, height: worldHeight),
              worldWidth: worldWidth,
              worldHeight: worldHeight,
              outputWidth: outputWidth,
              outputHeight: outputHeight
            ),
            sourceRect: sourceRect
          )
        ))
    case .testPattern:
      commands.append(
        .testPattern(
          TestPatternComponent(
            timeSeconds: timeSeconds,
            destinationRect: SIMD4<UInt32>(
              0,
              0,
              UInt32(max(outputWidth, 0)),
              UInt32(max(outputHeight, 0))
            )
          )
        ))
    }
  }
}

private func scaledPixelRect(
  _ rect: SIMD4<UInt32>,
  worldWidth: Int,
  worldHeight: Int,
  outputWidth: Int,
  outputHeight: Int
) -> SIMD4<UInt32> {
  let scaleX = Float(max(outputWidth, 1)) / Float(max(worldWidth, 1))
  let scaleY = Float(max(outputHeight, 1)) / Float(max(worldHeight, 1))
  let x0 = scaledCoordinate(rect.x, scale: scaleX, limit: outputWidth)
  let y0 = scaledCoordinate(rect.y, scale: scaleY, limit: outputHeight)
  let x1 = max(x0, scaledCoordinate(rect.z, scale: scaleX, limit: outputWidth))
  let y1 = max(y0, scaledCoordinate(rect.w, scale: scaleY, limit: outputHeight))
  return SIMD4<UInt32>(x0, y0, x1, y1)
}

private func scaledCoordinate(_ value: UInt32, scale: Float, limit: Int) -> UInt32 {
  let scaled = Int((Float(value) * scale).rounded(.down))
  return UInt32(min(max(scaled, 0), max(limit, 0)))
}

extension FillSolidColorComponent {
  fileprivate var color: SIMD4<Float> {
    SIMD4<Float>(red, green, blue, alpha)
  }
}

extension FillLinearGradientComponent {
  fileprivate var start: SIMD2<Float> {
    SIMD2<Float>(startX, startY)
  }

  fileprivate var end: SIMD2<Float> {
    SIMD2<Float>(endX, endY)
  }

  fileprivate var startColor: SIMD4<Float> {
    SIMD4<Float>(startRed, startGreen, startBlue, startAlpha)
  }

  fileprivate var endColor: SIMD4<Float> {
    SIMD4<Float>(endRed, endGreen, endBlue, endAlpha)
  }
}

extension FillRadialGradientComponent {
  fileprivate var center: SIMD2<Float> {
    SIMD2<Float>(centerX, centerY)
  }

  fileprivate var innerColor: SIMD4<Float> {
    SIMD4<Float>(innerRed, innerGreen, innerBlue, innerAlpha)
  }

  fileprivate var outerColor: SIMD4<Float> {
    SIMD4<Float>(outerRed, outerGreen, outerBlue, outerAlpha)
  }
}

extension FillConicGradientComponent {
  fileprivate var center: SIMD2<Float> {
    SIMD2<Float>(centerX, centerY)
  }

  fileprivate var startColor: SIMD4<Float> {
    SIMD4<Float>(startRed, startGreen, startBlue, startAlpha)
  }

  fileprivate var endColor: SIMD4<Float> {
    SIMD4<Float>(endRed, endGreen, endBlue, endAlpha)
  }
}

extension FillClip {
  fileprivate func rect(width canvasWidth: Int, height canvasHeight: Int) -> SIMD4<UInt32> {
    let canvasWidth = max(canvasWidth, 0)
    let canvasHeight = max(canvasHeight, 0)
    let x0 = clippedPixel(left, limit: canvasWidth)
    let x1 = max(x0, canvasWidth - clippedPixel(right, limit: canvasWidth))
    let y0 = clippedPixel(top, limit: canvasHeight)
    let y1 = max(y0, canvasHeight - clippedPixel(bottom, limit: canvasHeight))
    return SIMD4<UInt32>(UInt32(x0), UInt32(y0), UInt32(x1), UInt32(y1))
  }

  fileprivate func rect(
    worldWidth: Int,
    worldHeight: Int,
    outputWidth: Int,
    outputHeight: Int
  ) -> SIMD4<UInt32> {
    scaledPixelRect(
      rect(width: worldWidth, height: worldHeight),
      worldWidth: worldWidth,
      worldHeight: worldHeight,
      outputWidth: outputWidth,
      outputHeight: outputHeight
    )
  }

  fileprivate func clippedPixel(_ value: Float, limit: Int) -> Int {
    min(max(Int(value.rounded(.down)), 0), limit)
  }
}

extension ImageComponent {
  /// The part of `source` to draw, `(x, y, width, height)` in texture coordinates: the crop and
  /// visible part of the layer, within the region of the image that covers the Canvas.
  fileprivate func sourceRect(
    of source: MetalVideoSource, _ worldWidth: Int, _ worldHeight: Int
  ) -> SIMD4<Float>? {
    guard case .nv12Textures(_, let lumaTexture, _, _, _, _) = source else { return nil }
    let cover = Self.coverRegion(
      canvasWidth: Float(max(worldWidth, 1)),
      canvasHeight: Float(max(worldHeight, 1)),
      imageWidth: Float(lumaTexture.width),
      imageHeight: Float(lumaTexture.height)
    )
    let frame = placement.sourceRect(width: worldWidth, height: worldHeight)
    return SIMD4<Float>(
      frame.x * cover.x + cover.z,
      frame.y * cover.y + cover.w,
      frame.z * cover.x,
      frame.w * cover.y
    )
  }
}

extension InputDeviceComponent {
  fileprivate func sourceRect(width: Int, height: Int, intrinsicSize: SIMD2<Float>? = nil) -> SIMD4<
    Float
  > {
    let canvasWidth = Float(max(width, 1))
    let canvasHeight = Float(max(height, 1))
    var source = sourceCropRect(in: intrinsicSize).rect
    if let size = intrinsicSize {
      source /= SIMD4(lowHalf: size, highHalf: size)
    }
    let visibleDestination = visibleDestinationFractions(
      canvasWidth: canvasWidth,
      canvasHeight: canvasHeight,
      intrinsicSize: intrinsicSize
    )
    return SIMD4<Float>(
      source.x + source.z * visibleDestination.x,
      source.y + source.w * visibleDestination.y,
      source.z * visibleDestination.z,
      source.w * visibleDestination.w
    )
  }

  fileprivate func destinationRect(width: Int, height: Int, intrinsicSize: SIMD2<Float>? = nil)
    -> SIMD4<UInt32>
  {
    let canvasWidth = Float(max(width, 1))
    let canvasHeight = Float(max(height, 1))
    let rect = clippedDestinationPixelRect(
      canvasWidth: canvasWidth,
      canvasHeight: canvasHeight,
      intrinsicSize: intrinsicSize
    )
    let x0 = UInt32(max(Int(rect.x.rounded(.down)), 0))
    let y0 = UInt32(max(Int(rect.y.rounded(.down)), 0))
    let x1 = UInt32(max(Int((rect.x + rect.z).rounded(.down)), Int(x0)))
    let y1 = UInt32(max(Int((rect.y + rect.w).rounded(.down)), Int(y0)))
    return SIMD4<UInt32>(x0, y0, x1, y1)
  }

  private func sourceCropRect(in intrinsicSize: SIMD2<Float>?)
    -> (rect: SIMD4<Float>, extentError: SIMD2<Float>)
  {
    func axis(_ before: Float, _ after: Float, _ length: Float?)
      -> (origin: Float, extent: Float, error: Float)
    {
      let leading = min(max(before, 0), 100)
      let trailing = min(max(after, 0), 100)
      guard let length else {
        // Cameras use normalized coordinates.
        return (leading / 100, max(0, 1 - leading / 100 - trailing / 100), 0)
      }
      // Two fractional insets can leave an integer number of pixels. Subtract
      // in Double before narrowing, and account for the precision of the saved
      // percentages even when the remaining extent is very small.
      let origin = Double(leading) * Double(length) / 100
      let endInset = Double(trailing) * Double(length) / 100
      let extent = Float(max(0, Double(length) - origin - endInset))
      // The render graph rounds each saved fraction to Float, then multiplies
      // it by 100. Allow half an ULP for each conversion and for the final extent.
      func insetError(_ percent: Float) -> Float {
        ((percent / 100).ulp + percent.ulp / 100) * length / 2
      }
      let tolerance = insetError(leading) + insetError(trailing) + extent.ulp / 2
      return (screenPixel(Float(origin)), screenPixel(extent, tolerance: tolerance), tolerance)
    }
    let x = axis(sourceCropLeft, sourceCropRight, intrinsicSize?.x)
    let y = axis(sourceCropTop, sourceCropBottom, intrinsicSize?.y)
    return (SIMD4(x.origin, y.origin, x.extent, y.extent), SIMD2(x.error, y.error))
  }

  // Use Direct's tolerance for normalized coordinates. A saved 63 / 1920
  // can otherwise start at pixel 62 after conversion back to Canvas pixels.
  private func screenPixel(_ value: Float, tolerance: Float = 0) -> Float {
    let nearest = value.rounded()
    return abs(value - nearest) <= max(2 * value.ulp, tolerance) ? nearest : value
  }

  fileprivate func unclippedDestinationPixelRect(
    canvasWidth: Float,
    canvasHeight: Float,
    intrinsicSize: SIMD2<Float>?
  ) -> SIMD4<Float> {
    let (source, extentError) = sourceCropRect(in: intrinsicSize)
    if intrinsicSize == nil {
      return SIMD4(
        destinationX, destinationY, canvasWidth * source.z * destinationScaleX,
        canvasHeight * source.w * destinationScaleY)
    }
    // A fractional crop can become integral only after scaling. Carry the
    // insets' uncertainty through the multiplication, then truncate the signed
    // extent before adding the position so mirroring preserves its size.
    func scaledExtent(_ extent: Float, by scale: Float, error: Float) -> Float {
      let scaled = extent * scale
      let tolerance = error * abs(scale) + (extent * scale.ulp + scaled.ulp) / 2
      return screenPixel(scaled, tolerance: tolerance).rounded(.towardZero)
    }
    // Quantize the origin once. Adding an integral extent to a value just
    // below a pixel boundary can otherwise round only the far edge up.
    return SIMD4(
      screenPixel(destinationX).rounded(.down), screenPixel(destinationY).rounded(.down),
      scaledExtent(source.z, by: destinationScaleX, error: extentError.x),
      scaledExtent(source.w, by: destinationScaleY, error: extentError.y))
  }

  fileprivate func clippedDestinationPixelRect(
    canvasWidth: Float,
    canvasHeight: Float,
    intrinsicSize: SIMD2<Float>?
  ) -> SIMD4<Float> {
    let rect = unclippedDestinationPixelRect(
      canvasWidth: canvasWidth, canvasHeight: canvasHeight, intrinsicSize: intrinsicSize
    )
    let x0 = min(max(min(rect.x, rect.x + rect.z), 0), canvasWidth)
    let y0 = min(max(min(rect.y, rect.y + rect.w), 0), canvasHeight)
    let x1 = min(max(max(rect.x, rect.x + rect.z), x0), canvasWidth)
    let y1 = min(max(max(rect.y, rect.y + rect.w), y0), canvasHeight)
    return SIMD4<Float>(x0, y0, x1 - x0, y1 - y0)
  }

  fileprivate func visibleDestinationFractions(
    canvasWidth: Float,
    canvasHeight: Float,
    intrinsicSize: SIMD2<Float>?
  ) -> SIMD4<Float> {
    let full = unclippedDestinationPixelRect(
      canvasWidth: canvasWidth, canvasHeight: canvasHeight, intrinsicSize: intrinsicSize
    )
    let clipped = clippedDestinationPixelRect(
      canvasWidth: canvasWidth,
      canvasHeight: canvasHeight,
      intrinsicSize: intrinsicSize
    )
    guard full.z != 0, full.w != 0, clipped.z > 0, clipped.w > 0 else {
      return SIMD4<Float>(0, 0, 0, 0)
    }
    return SIMD4<Float>(
      (clipped.x - full.x) / full.z,
      (clipped.y - full.y) / full.w,
      clipped.z / full.z,
      clipped.w / full.w
    )
  }
}
