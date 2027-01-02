// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import Foundation
import LDTXInternalProtocols
import Metal

/// Builds the compute pipeline that draws an NV12 frame into a region of a BGRA drawable.
public enum PreviewRegionPipeline {
  public static func make(device: MTLDevice) throws -> MTLComputePipelineState {
    let library = try MetalBundleLibrary.make(
      device: device, bundleOf: PreviewRegionPipelineBundleToken.self)
    guard let function = library.makeFunction(name: "previewNV12RegionKernel") else {
      throw VideoCompositorError.shaderCompilationFailed("previewNV12RegionKernel was not found.")
    }
    return try device.makeComputePipelineState(function: function)
  }

  /// Bind the current region's sample location in source luma pixels. A region
  /// without a color frame must not inherit the preceding Canvas's offset.
  public static func setChromaLocation(
    of buffer: CVPixelBuffer?, on encoder: MTLComputeCommandEncoder
  ) {
    var offset = CanvasVideoCompositor.ChromaGrid(buffer).offset
    encoder.setBytes(&offset, length: MemoryLayout.size(ofValue: offset), index: 3)
  }
}

private final class PreviewRegionPipelineBundleToken: NSObject {}
