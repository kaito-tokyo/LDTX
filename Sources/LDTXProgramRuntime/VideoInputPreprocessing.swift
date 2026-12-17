// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import Foundation
import LDTXInternalProtocols
import LDTXVideoComposition
import LDTXVideoRendering

#if canImport(Metal)
  import Metal
#endif

enum VideoInputPreprocessingMode: Hashable, Sendable {
  case passthrough
  case backgroundRemoval
}

struct VideoInputPipelineSpecification: Hashable, Sendable {
  var cameraID: String
  var captureSessionID: UUID?
  var mode: VideoInputPreprocessingMode
  var colorRangeOverride: CameraInputColorRangeOverride = .unspecified
}

struct PreparedVideoInput {
  var frame: CapturedVideoFrame
  #if canImport(Metal)
    var alphaTexture: MTLTexture?
    var alphaMaskKind: MetalVideoAlphaMaskKind?

    init(
      frame: CapturedVideoFrame,
      alphaTexture: MTLTexture? = nil,
      alphaMaskKind: MetalVideoAlphaMaskKind? = nil
    ) {
      self.frame = frame
      self.alphaTexture = alphaTexture
      self.alphaMaskKind = alphaMaskKind
    }
  #else
    init(frame: CapturedVideoFrame) {
      self.frame = frame
    }
  #endif
}

enum VideoInputPreprocessingResult {
  case ready(PreparedVideoInput)
  case preparing
  case unavailable
}

protocol VideoInputPreprocessing: AnyObject {
  func process(_ frame: CapturedVideoFrame) -> VideoInputPreprocessingResult
}

#if canImport(Metal)
  final class BackgroundRemovalVideoInputPreprocessorAdapter: VideoInputPreprocessing {
    private let implementation: any BackgroundRemovalPreprocessing

    init(implementation: any BackgroundRemovalPreprocessing) {
      self.implementation = implementation
    }

    func process(_ frame: CapturedVideoFrame) -> VideoInputPreprocessingResult {
      switch implementation.process(
        pixelBuffer: frame.pixelBuffer,
        sequenceNumber: frame.sequenceNumber
      ) {
      case .ready(let alphaTexture):
        .ready(
          PreparedVideoInput(
            frame: frame,
            alphaTexture: alphaTexture,
            alphaMaskKind: .foregroundShare
          ))
      case .preparing:
        .preparing
      case .unavailable:
        .unavailable
      }
    }
  }

  /// One renderer's input-key view of the shared `CameraInputStage`.
  ///
  /// The pipeline owns only which camera and mode each input key uses and the identity that
  /// changes when that mapping does; validation and segmentation are shared per camera.
  final class VideoInputPreprocessingPipeline {
    private(set) var id = UUID()
    let stage: CameraInputStage
    private var specificationsByInputKey: [String: VideoInputPipelineSpecification] = [:]

    init(stage: CameraInputStage) {
      self.stage = stage
    }

    /// Creates a pipeline with a stage of its own, shared with no other renderer.
    convenience init(
      device: MTLDevice,
      backgroundRemovalPreprocessorFactory: BackgroundRemovalPreprocessorFactory? = nil
    ) {
      self.init(
        stage: CameraInputStage(
          device: device,
          backgroundRemovalPreprocessorFactory: backgroundRemovalPreprocessorFactory))
    }

    func reset() {
      id = UUID()
      specificationsByInputKey = [:]
    }

    @discardableResult
    func synchronize(specifications: [String: VideoInputPipelineSpecification]) -> Bool {
      guard specifications != specificationsByInputKey else { return false }
      reset()
      specificationsByInputKey = specifications
      return true
    }

    func process(
      _ frame: CapturedVideoFrame,
      forInputKey inputKey: String
    ) -> VideoInputPreprocessingResult {
      guard let specification = specificationsByInputKey[inputKey] else { return .unavailable }
      return stage.process(frame, cameraID: specification.cameraID, mode: specification.mode)
    }
  }

  struct VideoInputMetalTextures {
    let lumaTexture: MTLTexture
    let chromaTexture: MTLTexture

    /// Views the planes directly; see `NV12PlaneTextures` for why no texture cache is used. The
    /// views are normalized because the canvas compositor samples them with a hardware sampler.
    init(pixelBuffer: CVPixelBuffer, device: MTLDevice) throws {
      let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
      let textures: NV12PlaneTextures
      do {
        textures = try NV12PlaneTextures(
          pixelBuffer: pixelBuffer, device: device, normalized: true)
      } catch NV12PlaneTextures.Failure.unsupportedPixelFormat {
        throw VideoCompositorError.unsupportedPixelBufferFormat(format)
      } catch {
        throw VideoCompositorError.textureCreationFailed
      }
      lumaTexture = textures.luma
      chromaTexture = textures.chroma
    }

    func makeSource(
      from input: PreparedVideoInput,
      contentKind: VideoFrameContentKind = .captured
    ) -> MetalVideoSource {
      return .nv12Textures(
        pixelBuffer: input.frame.pixelBuffer,
        lumaTexture: lumaTexture,
        chromaTexture: chromaTexture,
        alphaTexture: input.alphaTexture,
        alphaMaskKind: input.alphaMaskKind,
        contentKind: contentKind
      )
    }
  }
#endif
