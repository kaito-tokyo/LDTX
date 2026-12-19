// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#if os(Linux)
  import FoundationEssentials
  internal import Glibc
#else
  import Foundation
#endif

/// A still image that covers the Canvas.
///
/// At a scale of one the image keeps its aspect ratio and is enlarged or reduced until it covers
/// the Canvas, centered, with what extends beyond the Canvas cut off. The crop insets, in
/// percent of that covering region, and the destination place it as they do for a camera.
public struct ImageComponent: ProgramComponentParameters {
  /// The image file to show, or `nil` when no image is assigned.
  public var imageURL: URL?
  public var sourceCropTop: Float
  public var sourceCropRight: Float
  public var sourceCropBottom: Float
  public var sourceCropLeft: Float
  /// The destination origin in Canvas pixels.
  public var destinationX: Float
  public var destinationY: Float
  public var destinationScaleX: Float
  public var destinationScaleY: Float

  public init(
    imageURL: URL? = nil,
    sourceCropTop: Float = 0,
    sourceCropRight: Float = 0,
    sourceCropBottom: Float = 0,
    sourceCropLeft: Float = 0,
    destinationX: Float = 0,
    destinationY: Float = 0,
    destinationScaleX: Float = 1,
    destinationScaleY: Float = 1
  ) {
    self.imageURL = imageURL
    self.sourceCropTop = sourceCropTop
    self.sourceCropRight = sourceCropRight
    self.sourceCropBottom = sourceCropBottom
    self.sourceCropLeft = sourceCropLeft
    self.destinationX = destinationX
    self.destinationY = destinationY
    self.destinationScaleX = destinationScaleX
    self.destinationScaleY = destinationScaleY
  }

  /// The crop and placement, in the form a camera uses.
  public var placement: InputDeviceComponent {
    InputDeviceComponent(
      sourceCropTop: sourceCropTop,
      sourceCropRight: sourceCropRight,
      sourceCropBottom: sourceCropBottom,
      sourceCropLeft: sourceCropLeft,
      destinationX: destinationX,
      destinationY: destinationY,
      destinationScaleX: destinationScaleX,
      destinationScaleY: destinationScaleY
    )
  }

  /// The part of an image, in texture coordinates `(width, height, x, y)`, that covers a
  /// Canvas: the whole image scaled by one factor until it covers the Canvas, centered.
  ///
  /// A Canvas coordinate `uv` in [0, 1] maps to `uv * region.xy + region.zw` in the image.
  /// Any zero or non-finite size gives the whole image.
  public static func coverRegion(
    canvasWidth: Float, canvasHeight: Float, imageWidth: Float, imageHeight: Float
  ) -> SIMD4<Float> {
    guard
      [canvasWidth, canvasHeight, imageWidth, imageHeight].allSatisfy({ $0.isFinite && $0 > 0 })
    else { return SIMD4<Float>(1, 1, 0, 0) }
    let canvasAspect = canvasWidth / canvasHeight
    let imageAspect = imageWidth / imageHeight
    let shownWidth = canvasAspect < imageAspect ? canvasAspect / imageAspect : 1
    let shownHeight = canvasAspect < imageAspect ? 1 : imageAspect / canvasAspect
    return SIMD4<Float>(shownWidth, shownHeight, (1 - shownWidth) / 2, (1 - shownHeight) / 2)
  }
}
