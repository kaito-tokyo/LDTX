// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

/// Refines the foreground probability of the segmentation model into the mask a canvas draws.
///
/// Each texel becomes the share of the foreground (probability at least `foregroundThreshold`) in
/// the 5x5 window around it, counting only the texels inside the mask. The canvas samples the
/// refined mask bilinearly at the frame size, and a pixel is in the foreground when the share is at
/// least one half (`MetalVideoAlphaMaskKind.foregroundShare`).
///
/// This is the mask refinement of the MaskCompositor of obs-backgroundremoval (RefineMask), run on
/// the CPU because the model writes its probability there. The refiner keeps its buffers between
/// frames; use one refiner from one thread at a time.
public final class BackgroundRemovalMaskRefiner {
  /// The foreground probability threshold of the refinement, the one the model is trained for.
  public static let foregroundThreshold: Float = 0.5
  /// The distance from a texel to the edge of its window; the window is 5x5.
  static let windowRadius = 2

  public let width: Int
  public let height: Int
  /// The refined mask of the latest `refine`: the share of the foreground in 8 bits, row-major,
  /// `width` bytes per row.
  public private(set) var share: [UInt8]
  /// 1 for a foreground texel, 0 otherwise.
  private var foreground: [UInt8]
  /// The foreground texels of each row within the window's width around each texel.
  private var rowCounts: [UInt8]

  public init(width: Int, height: Int) {
    precondition(width > 0 && height > 0, "The mask must have at least one texel")
    self.width = width
    self.height = height
    share = [UInt8](repeating: 0, count: width * height)
    foreground = [UInt8](repeating: 0, count: width * height)
    rowCounts = [UInt8](repeating: 0, count: width * height)
  }

  /// Refines the probability at `probability[y * yStride + x * xStride]` into `share`. A
  /// probability that is not a number is background.
  public func refine(
    probability: UnsafePointer<Float16>,
    yStride: Int,
    xStride: Int
  ) {
    let threshold = Float16(Self.foregroundThreshold)
    for y in 0..<height {
      for x in 0..<width {
        foreground[y * width + x] = probability[y * yStride + x * xStride] >= threshold ? 1 : 0
      }
    }
    refineForeground()
  }

  private func refineForeground() {
    let radius = Self.windowRadius
    let width = width
    let height = height
    foreground.withUnsafeBufferPointer { foreground in
      rowCounts.withUnsafeMutableBufferPointer { rowCounts in
        for y in 0..<height {
          let row = y * width
          for x in 0..<width {
            var count: UInt8 = 0
            for tx in max(x - radius, 0)...min(x + radius, width - 1) {
              count += foreground[row + tx]
            }
            rowCounts[row + x] = count
          }
        }
      }
    }
    rowCounts.withUnsafeBufferPointer { rowCounts in
      share.withUnsafeMutableBufferPointer { share in
        for y in 0..<height {
          let lowY = max(y - radius, 0)
          let highY = min(y + radius, height - 1)
          for x in 0..<width {
            var count = 0
            for ty in lowY...highY {
              count += Int(rowCounts[ty * width + x])
            }
            let inside = (min(x + radius, width - 1) - max(x - radius, 0) + 1) * (highY - lowY + 1)
            share[y * width + x] = Self.unorm8(count: count, inside: inside)
          }
        }
      }
    }
  }

  /// count / inside in 8 bits, rounded to the nearest as a GPU stores a normalized 8-bit value.
  static func unorm8(count: Int, inside: Int) -> UInt8 {
    UInt8((count * 255 * 2 + inside) / (inside * 2))
  }
}
