// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import LDTXInternalProtocols
import LDTXVideoComposition
import Metal
import OSLog

/// Decodes the images that Image Video Components show, away from rendering, and keeps one
/// decoded copy of each for every Canvas that draws it.
///
/// An image is decoded once into a full-range BT.709 NV12 pixel buffer, which the compositor
/// draws through the camera path, plus an 8-bit alpha plane when any pixel is not opaque.
/// Images longer than ``maximumPixelLength`` on either side are reduced first, keeping their
/// aspect ratio. Rendering only looks up finished images: until an image has been decoded, or
/// when it cannot be decoded, its Image draws nothing.
// @unchecked Sendable: `entries` and `owners` are read and written only inside `lock`. Decoding
// runs on `queue`, and a finished `MetalVideoSource` is immutable once stored.
public final class ProgramImageStore: @unchecked Sendable {
  /// The longest side an image keeps after decoding, in pixels.
  public static let maximumPixelLength = 3840

  fileprivate enum Entry {
    case decoding
    case ready(MetalVideoSource)
    case failed
  }

  private let lock = NSLock()
  private var entries: [URL: Entry] = [:]
  private var owners: [String: Set<URL>] = [:]
  private let device: (any MTLDevice)?
  private let queue = DispatchQueue(
    label: "tokyo.kaito.ldtx.image-decoder", qos: .userInitiated)

  private static let logger = Logger(subsystem: "tokyo.kaito.ldtx", category: "image-store")

  public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) {
    self.device = device
  }

  /// Keeps the images `owner` draws, decoding the ones not yet decoded, and releases images that
  /// no owner draws any longer.
  public func retain(_ urls: Set<URL>, owner: String) {
    retain([owner: urls])
  }

  /// Apply a Program switch to all affected Canvases together. An image
  /// moving between them must not be evicted and decoded a second time.
  /// A Canvas whose projection failed keeps its previous ownership.
  public func retain(_ updates: [String: Set<URL>]) {
    guard !updates.isEmpty else { return }
    let added: [URL] = lock.withLock {
      for (owner, urls) in updates {
        owners[owner] = urls.isEmpty ? nil : urls
      }
      let wanted = owners.values.reduce(into: Set<URL>()) { $0.formUnion($1) }
      entries = entries.filter { wanted.contains($0.key) }
      let added = wanted.filter { entries[$0] == nil }
      for url in added { entries[url] = .decoding }
      return Array(added)
    }
    for url in added {
      queue.async { [weak self] in self?.decode(url) }
    }
  }

  /// The decoded image at `url`, or `nil` while it is being decoded, when it cannot be decoded,
  /// or when no owner retains it.
  public func source(for url: URL) -> MetalVideoSource? {
    snapshot().source(for: url)
  }

  // @unchecked Sendable: finished Metal sources are immutable. A queued
  // Program keeps the dictionary even if the next Program releases its URLs.
  struct Snapshot: @unchecked Sendable {
    fileprivate let entries: [URL: Entry]

    func source(for url: URL) -> MetalVideoSource? {
      guard case .ready(let source) = entries[url] else { return nil }
      return source
    }
  }

  func snapshot() -> Snapshot {
    lock.withLock { Snapshot(entries: entries) }
  }

  /// Waits until every image retained before this call has finished decoding or failed.
  func waitUntilDecoded() {
    queue.sync {}
  }

  private func decode(_ url: URL) {
    guard lock.withLock({ entries[url] != nil }) else { return }
    let result: Entry
    do {
      guard let device else { throw ProgramImageStoreError.metalDeviceUnavailable }
      result = .ready(try Self.decode(url, device: device))
    } catch {
      Self.logger.error(
        "Image decoding failed: \((error as NSError).domain, privacy: .public) code=\((error as NSError).code, privacy: .public) detail=\(error.localizedDescription, privacy: .private)"
      )
      result = .failed
    }
    lock.withLock {
      guard entries[url] != nil else { return }
      entries[url] = result
    }
  }

  /// The pixel size an image of `width` × `height` is decoded to: reduced to fit
  /// `maximumPixelLength`, keeping its aspect ratio, then rounded down to even sizes for 4:2:0.
  static func decodedSize(width: Int, height: Int) -> (width: Int, height: Int)? {
    guard width > 0, height > 0 else { return nil }
    let scale = min(1, Double(maximumPixelLength) / Double(max(width, height)))
    func even(_ length: Int) -> Int {
      max(2, Int((Double(length) * scale).rounded()) & ~1)
    }
    return (even(width), even(height))
  }

  static func decode(_ url: URL, device: any MTLDevice) throws -> MetalVideoSource {
    #if os(macOS)
      let accessed = url.startAccessingSecurityScopedResource()
      defer { if accessed { url.stopAccessingSecurityScopedResource() } }
    #endif
    guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil),
      CGImageSourceGetCount(imageSource) > 0
    else { throw ProgramImageStoreError.unreadableImage }
    let properties =
      CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any] ?? [:]
    let pixelWidth = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
    let pixelHeight = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
    // The thumbnail applies the EXIF orientation and reduces large images while decoding.
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: min(
        maximumPixelLength, max(pixelWidth, pixelHeight, 1)),
    ]
    guard
      let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary),
      let size = decodedSize(width: image.width, height: image.height)
    else { throw ProgramImageStoreError.unreadableImage }
    let hasAlpha =
      switch image.alphaInfo {
      case .none, .noneSkipFirst, .noneSkipLast: false
      default: true
      }
    return try makeSource(
      image, width: size.width, height: size.height, hasAlpha: hasAlpha, device: device)
  }

  /// Draws `image` in sRGB, then converts it to full-range BT.709 NV12 with straight alpha.
  ///
  /// The nonlinear sRGB values go through the BT.709 matrix as fills and Clocks do, without a
  /// change of transfer function.
  static func makeSource(
    _ image: CGImage, width: Int, height: Int, hasAlpha: Bool, device: any MTLDevice
  ) throws -> MetalVideoSource {
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
      throw ProgramImageStoreError.conversionFailed
    }
    let argbRowBytes = width * 4
    var argb = [UInt8](repeating: 0, count: argbRowBytes * height)
    let drawn = argb.withUnsafeMutableBytes { bytes -> Bool in
      guard
        let context = CGContext(
          data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
          bytesPerRow: argbRowBytes, space: colorSpace,
          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue)
      else { return false }
      context.interpolationQuality = .high
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    guard drawn else { throw ProgramImageStoreError.conversionFailed }
    // An image that stores alpha but is opaque everywhere is drawn without an alpha plane.
    let hasAlpha = hasAlpha && stride(from: 0, to: argb.count, by: 4).contains { argb[$0] != 255 }

    var pixelBuffer: CVPixelBuffer?
    let attributes: [CFString: Any] = [
      kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
      kCVPixelBufferMetalCompatibilityKey: true,
    ]
    guard
      CVPixelBufferCreate(
        kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        attributes as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
      let pixelBuffer
    else { throw ProgramImageStoreError.conversionFailed }
    CVBufferSetAttachments(
      pixelBuffer,
      [
        kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
        kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
        kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
      ] as CFDictionary, .shouldPropagate)

    var alpha: [UInt8]?
    let converted = argb.withUnsafeMutableBytes { bytes -> vImage_Error in
      var source = vImage_Buffer(
        data: bytes.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width),
        rowBytes: argbRowBytes)
      if hasAlpha {
        // The canvas blends straight alpha, so color must not stay multiplied by alpha.
        let error = vImageUnpremultiplyData_ARGB8888(&source, &source, vImage_Flags(kvImageNoFlags))
        guard error == kvImageNoError else { return error }
        var plane = [UInt8](repeating: 0, count: width * height)
        let extracted = plane.withUnsafeMutableBytes { planeBytes -> vImage_Error in
          var destination = vImage_Buffer(
            data: planeBytes.baseAddress, height: vImagePixelCount(height),
            width: vImagePixelCount(width), rowBytes: width)
          return vImageExtractChannel_ARGB8888(
            &source, &destination, 0, vImage_Flags(kvImageNoFlags))
        }
        guard extracted == kvImageNoError else { return extracted }
        alpha = plane
      }
      return convertToNV12(&source, pixelBuffer: pixelBuffer)
    }
    guard converted == kvImageNoError else { throw ProgramImageStoreError.conversionFailed }

    let planes = try NV12PlaneTextures(pixelBuffer: pixelBuffer, device: device, normalized: true)
    var alphaTexture: (any MTLTexture)?
    if let alpha {
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .r8Uint, width: width, height: height, mipmapped: false)
      descriptor.usage = .shaderRead
      descriptor.storageMode = .shared
      guard let texture = device.makeTexture(descriptor: descriptor) else {
        throw ProgramImageStoreError.conversionFailed
      }
      alpha.withUnsafeBytes {
        texture.replace(
          region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
          withBytes: $0.baseAddress!, bytesPerRow: width)
      }
      alphaTexture = texture
    }
    return .nv12Textures(
      pixelBuffer: pixelBuffer, lumaTexture: planes.luma, chromaTexture: planes.chroma,
      alphaTexture: alphaTexture, alphaMaskKind: alphaTexture == nil ? nil : .oneComponent8,
      contentKind: .captured)
  }

  private static func convertToNV12(
    _ source: inout vImage_Buffer, pixelBuffer: CVPixelBuffer
  ) -> vImage_Error {
    var pixelRange = vImage_YpCbCrPixelRange(
      Yp_bias: 0, CbCr_bias: 128, YpRangeMax: 255, CbCrRangeMax: 255, YpMax: 255, YpMin: 0,
      CbCrMax: 255, CbCrMin: 0)
    // BT.709, the matrix the canvas uses for every other component.
    let (kr, kb): (Float, Float) = (0.2126, 0.0722)
    let kg = 1 - kr - kb
    var matrix = vImage_ARGBToYpCbCrMatrix(
      R_Yp: kr, G_Yp: kg, B_Yp: kb,
      R_Cb: -kr / (2 * (1 - kb)), G_Cb: -kg / (2 * (1 - kb)), B_Cb_R_Cr: 0.5,
      G_Cr: -kg / (2 * (1 - kr)), B_Cr: -kb / (2 * (1 - kr)))
    var conversion = vImage_ARGBToYpCbCr()
    let generated = vImageConvert_ARGBToYpCbCr_GenerateConversion(
      &matrix, &pixelRange, &conversion, kvImageARGB8888,
      kvImage420Yp8_CbCr8, vImage_Flags(kvImageNoFlags))
    guard generated == kvImageNoError else { return generated }
    guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else {
      return vImage_Error(kvImageInvalidParameter)
    }
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
    func plane(_ index: Int) -> vImage_Buffer {
      vImage_Buffer(
        data: CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, index),
        height: vImagePixelCount(CVPixelBufferGetHeightOfPlane(pixelBuffer, index)),
        width: vImagePixelCount(CVPixelBufferGetWidthOfPlane(pixelBuffer, index)),
        rowBytes: CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, index))
    }
    var luma = plane(0)
    var chroma = plane(1)
    return vImageConvert_ARGB8888To420Yp8_CbCr8(
      &source, &luma, &chroma, &conversion, nil, vImage_Flags(kvImageNoFlags))
  }
}

enum ProgramImageStoreError: Error {
  case metalDeviceUnavailable
  case unreadableImage
  case conversionFailed
}
