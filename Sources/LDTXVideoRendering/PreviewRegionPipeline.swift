// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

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
}

private final class PreviewRegionPipelineBundleToken: NSObject {}
