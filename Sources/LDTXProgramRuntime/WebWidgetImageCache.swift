// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation
import ImageIO
import LDTXWebWidgetWire
import Metal
import OSLog

/// Fetches, decodes and caches the images a Web Widget page shows, keyed by `currentSrc`.
///
/// Fetching never blocks a frame: `texture(for:)` returns a cached texture or nil, and starts a
/// fetch in the background for a URL it has not seen. A frame drawn before an image is ready skips
/// it. Images come from an untrusted page, so each is bounded in bytes and pixels before it is
/// decoded, and the decoded textures are bounded by a least-recently-used byte budget. An image
/// that fails or exceeds a limit is not fetched again while it stays in the failure list. Animated
/// images show their first frame.
// @unchecked Sendable: All mutable state is read and written only inside `lock`; fetches run on
// URLSession's and the decode queue's threads and touch the state only through `lock`.
final class WebWidgetImageCache: @unchecked Sendable {
  struct Limits: Sendable {
    /// The most bytes fetched for one image.
    var maximumByteCount = 16 << 20
    /// The longest side of one image, in pixels: the largest texture side Apple GPUs support.
    var maximumDimension = 16_384
    /// The most pixels of one image, which bounds its decoded bytes as a 4096-pixel square did,
    /// while a wide banner still fits.
    var maximumPixelCount = 4_096 * 4_096
    /// The most bytes of decoded textures kept.
    var maximumCacheByteCount = 128 << 20
    /// The most images fetched at once.
    var maximumConcurrentFetches = 8
    /// The most URLs remembered as failed.
    var maximumFailureCount = 1_024
  }

  enum Failure: Error, Equatable {
    case unsupportedScheme
    case tooLarge
    case undecodable
    case textureCreationFailed
  }

  private struct Entry {
    var texture: MTLTexture
    var byteCount: Int
  }

  private let device: MTLDevice
  private let limits: Limits
  private let session: SessionOwner
  private let lock = NSLock()
  /// Downloads in progress, cancelled when the cache goes away.
  private var downloads: [String: Task<Void, Never>] = [:]
  private var entries: [String: Entry] = [:]
  /// URLs from least to most recently used.
  private var order: [String] = []
  private var byteCount = 0
  private var inFlight: Set<String> = []
  private var failures: [String] = []
  private var failed: Set<String> = []
  private let decodeQueue = DispatchQueue(
    label: "tokyo.kaito.ldtx.web-widget-images", qos: .utility)
  private let logger = Logger(subsystem: "tokyo.kaito.ldtx", category: "web-widget")

  init(device: MTLDevice, limits: Limits = .init()) {
    self.device = device
    self.limits = limits
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    configuration.timeoutIntervalForRequest = 30
    configuration.timeoutIntervalForResource = 60
    session = SessionOwner(URLSession(configuration: configuration))
  }

  deinit {
    for download in downloads.values { download.cancel() }
  }

  /// Invalidates the session once nothing can start a task on it anymore. Downloads keep their
  /// owner alive, so a download that starts after the cache is gone still finds a valid session:
  /// starting a task on an invalidated session raises an Objective-C exception, which aborts.
  private final class SessionOwner: Sendable {
    let session: URLSession
    init(_ session: URLSession) { self.session = session }
    deinit { session.invalidateAndCancel() }
  }

  var cachedByteCount: Int { lock.withLock { byteCount } }

  /// The cached texture for `source`, or nil. Unlike `texture(for:)`, this neither starts a fetch
  /// nor marks the texture as recently used.
  func cachedTexture(for source: String) -> MTLTexture? {
    lock.withLock { entries[source]?.texture }
  }

  /// The cached texture for `source`, or nil. A source not yet seen starts loading.
  func texture(for source: String) -> MTLTexture? {
    let start: Bool = lock.withLock {
      if entries[source] != nil {
        if let index = order.lastIndex(of: source) { order.remove(at: index) }
        order.append(source)
        return false
      }
      guard !failed.contains(source), !inFlight.contains(source),
        inFlight.count < limits.maximumConcurrentFetches
      else { return false }
      inFlight.insert(source)
      return true
    }
    if start { fetch(source) }
    return lock.withLock { entries[source]?.texture }
  }

  /// Whether `source` has failed or exceeded a limit.
  func hasFailed(_ source: String) -> Bool {
    lock.withLock { failed.contains(source) }
  }

  private func fetch(_ source: String) {
    guard let url = URL(string: source), let scheme = url.scheme?.lowercased(),
      ["https", "http", "data"].contains(scheme)
    else {
      finish(source, .failure(.unsupportedScheme))
      return
    }
    let maximum = limits.maximumByteCount
    let owner = session
    let download = Task.detached { [weak self] in
      let result: Result<Data, Failure>
      do {
        result = try await Self.download(url, session: owner.session, maximumByteCount: maximum)
      } catch {
        result = .failure(.undecodable)
      }
      guard let self else { return }
      self.lock.withLock { _ = self.downloads.removeValue(forKey: source) }
      switch result {
      case .success(let data):
        self.decodeQueue.async { self.finish(source, self.decode(data)) }
      case .failure(let failure):
        self.finish(source, .failure(failure))
      }
    }
    lock.withLock { downloads[source] = download }
  }

  /// Downloads `url`, stopping as soon as the body exceeds `maximumByteCount`.
  private static func download(
    _ url: URL, session: URLSession, maximumByteCount: Int
  ) async throws -> Result<Data, Failure> {
    let (bytes, response) = try await session.bytes(from: url)
    guard response.expectedContentLength <= Int64(maximumByteCount) else {
      bytes.task.cancel()
      return .failure(.tooLarge)
    }
    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
      bytes.task.cancel()
      return .failure(.undecodable)
    }
    var data = Data()
    if response.expectedContentLength > 0 {
      data.reserveCapacity(Int(response.expectedContentLength))
    }
    for try await byte in bytes {
      data.append(byte)
      if data.count > maximumByteCount {
        bytes.task.cancel()
        return .failure(.tooLarge)
      }
    }
    return .success(data)
  }

  /// Decodes the first frame of `data` into a premultiplied sRGB RGBA8 texture.
  func decode(_ data: Data) -> Result<MTLTexture, Failure> {
    guard data.count <= limits.maximumByteCount else { return .failure(.tooLarge) }
    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithData(data as CFData, options),
      CGImageSourceGetCount(source) > 0,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options)
        as? [CFString: Any],
      let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
      let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
      width > 0, height > 0
    else { return .failure(.undecodable) }
    guard width <= limits.maximumDimension, height <= limits.maximumDimension,
      width * height <= limits.maximumPixelCount
    else {
      return .failure(.tooLarge)
    }
    guard
      let image = CGImageSourceCreateImageAtIndex(
        source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
      image.width == width, image.height == height
    else { return .failure(.undecodable) }
    let bytesPerRow = width * 4
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue)
    else { return .failure(.undecodable) }
    context.interpolationQuality = .none
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let pixels = context.data else { return .failure(.undecodable) }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = .shaderRead
    descriptor.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: descriptor) else {
      return .failure(.textureCreationFailed)
    }
    texture.replace(
      region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels,
      bytesPerRow: bytesPerRow)
    return .success(texture)
  }

  private func finish(_ source: String, _ result: Result<MTLTexture, Failure>) {
    lock.withLock {
      inFlight.remove(source)
      switch result {
      case .success(let texture):
        let size = texture.width * texture.height * 4
        entries[source] = Entry(texture: texture, byteCount: size)
        order.append(source)
        byteCount += size
        while byteCount > limits.maximumCacheByteCount, order.count > 1 {
          let evicted = order.removeFirst()
          if let removed = entries.removeValue(forKey: evicted) {
            byteCount -= removed.byteCount
          }
        }
      case .failure:
        failed.insert(source)
        failures.append(source)
        if failures.count > limits.maximumFailureCount {
          failed.remove(failures.removeFirst())
        }
      }
    }
    if case .failure(let failure) = result {
      logger.info(
        "Web widget image skipped: \(String(describing: failure), privacy: .public) source=\(source, privacy: .private)"
      )
    }
  }
}

/// Images resampled to the device pixels of the box they fill, as WebKit draws them: Core
/// Graphics with high interpolation quality, which filters a downscaled image where bilinear
/// sampling would alias (docs/web-widget-display-list.md, H47). Kept by source texture and size
/// up to a byte budget, and dropped all at once past it. Confined to the renderer queue.
final class WebWidgetImageResampler {
  private struct Key: Hashable {
    var texture: ObjectIdentifier
    var width: Int
    var height: Int
  }

  private let device: MTLDevice
  private let byteLimit: Int
  private var textures: [Key: (source: MTLTexture, resampled: MTLTexture)] = [:]
  private var byteCount = 0

  /// A rotated image's texture of target pixels: the source and the item's geometry.
  private struct RotatedKey: Hashable {
    var texture: ObjectIdentifier
    var map: [Float]
  }
  private var rotated: [RotatedKey: (source: MTLTexture, drawn: MTLTexture, rect: SIMD4<Float>)] =
    [:]

  init(device: MTLDevice, byteLimit: Int = 64 << 20) {
    self.device = device
    self.byteLimit = byteLimit
  }

  /// The pixel rectangle `item` covers at `scale` when it is drawn upright on whole device
  /// pixels; nil otherwise.
  static func devicePixels(of item: LDTXWebWidgetItem, scale: Float) -> (width: Int, height: Int)? {
    guard item.m.1 == 0, item.m.2 == 0, item.m.0 > 0, item.m.3 > 0 else { return nil }
    let edges = [
      (item.m.0 * item.x + item.m.4) * scale, (item.m.3 * item.y + item.m.5) * scale,
      item.m.0 * item.w * scale, item.m.3 * item.h * scale,
    ]
    guard edges.allSatisfy({ $0.isFinite && abs($0 - $0.rounded()) < 1e-3 }) else { return nil }
    let width = Int(edges[2].rounded())
    let height = Int(edges[3].rounded())
    guard width > 0, height > 0, width <= 16_384, height <= 16_384, width * height <= 4_096 * 4_096
    else { return nil }
    return (width, height)
  }

  /// `texture`, a premultiplied sRGB RGBA8 image, as a Core Graphics image; nil when it can't be.
  private static func image(of texture: MTLTexture) -> CGImage? {
    guard texture.pixelFormat == .rgba8Unorm, texture.storageMode == .shared else { return nil }
    var pixels = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
    texture.getBytes(
      &pixels, bytesPerRow: texture.width * 4,
      from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
    guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
    return CGImage(
      width: texture.width, height: texture.height, bitsPerComponent: 8, bitsPerPixel: 32,
      bytesPerRow: texture.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue),
      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }

  /// An image under a rotation or skew drawn by Core Graphics through the item's map, as WebKit
  /// draws it, into a texture of the target pixels its box touches, in its box snapped to target
  /// pixels, clipped to its rounded path when it has one: the texture and its canvas rectangle
  /// (H173). Nil when it can't be.
  func rotatedTexture(_ texture: MTLTexture, item: LDTXWebWidgetItem, scale: Float)
    -> (texture: MTLTexture, rect: SIMD4<Float>)?
  {
    let key = RotatedKey(
      texture: ObjectIdentifier(texture),
      map: [
        item.m.0, item.m.1, item.m.2, item.m.3, item.m.4, item.m.5, item.x, item.y, item.w, item.h,
        item.radius, scale,
      ])
    if let entry = rotated[key], entry.source === texture { return (entry.drawn, entry.rect) }
    let linear = SIMD4(item.m.0, item.m.1, item.m.2, item.m.3) * scale
    let shift = SIMD2(item.m.4, item.m.5) * scale
    let corners = [
      (item.x, item.y), (item.x + item.w, item.y), (item.x, item.y + item.h),
      (item.x + item.w, item.y + item.h),
    ].map { SIMD2(linear.x * $0.0 + linear.z * $0.1, linear.y * $0.0 + linear.w * $0.1) + shift }
    let low = corners.reduce(corners[0]) { pointwiseMin($0, $1) }.rounded(.down)
    let high = corners.reduce(corners[0]) { pointwiseMax($0, $1) }.rounded(.up)
    let width = Int(high.x - low.x)
    let height = Int(high.y - low.y)
    guard low.x.isFinite, low.y.isFinite, high.x.isFinite, high.y.isFinite, width > 0, height > 0,
      width <= 4_096, height <= 4_096, let image = Self.image(of: texture),
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue),
      let data = context.data
    else { return nil }
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    context.concatenate(
      CGAffineTransform(
        a: CGFloat(linear.x), b: CGFloat(linear.y), c: CGFloat(linear.z), d: CGFloat(linear.w),
        tx: CGFloat(shift.x - low.x), ty: CGFloat(shift.y - low.y)))
    // The box snapped to target pixels in its own coordinates, as boxes are (H61).
    let lowBox = (SIMD2(item.x, item.y) * scale).rounded(.toNearestOrAwayFromZero) / scale
    let highBox =
      (SIMD2(item.x + item.w, item.y + item.h) * scale).rounded(.toNearestOrAwayFromZero) / scale
    let box = CGRect(
      x: CGFloat(lowBox.x), y: CGFloat(lowBox.y), width: CGFloat(highBox.x - lowBox.x),
      height: CGFloat(highBox.y - lowBox.y))
    let radius = min(floor(max(item.radius, 0) * 64) / 64, min(item.w, item.h) / 2)
    if radius > 0 {
      let stretch = SIMD2(Float(box.width), Float(box.height)) / SIMD2(item.w, item.h)
      let local = CGRect(x: 0, y: 0, width: CGFloat(item.w), height: CGFloat(item.h))
      let path = WebWidgetShadows.roundedPath(local, radii: SIMD4(repeating: radius))
      context.addPath(
        path.copy(
          using: [
            CGAffineTransform(
              a: CGFloat(stretch.x), b: 0, c: 0, d: CGFloat(stretch.y), tx: box.minX,
              ty: box.minY)
          ]) ?? path)
      context.clip()
    }
    context.interpolationQuality = .high
    // The image upright in the flipped context.
    context.translateBy(x: box.minX, y: box.maxY)
    context.scaleBy(x: 1, y: -1)
    context.draw(image, in: CGRect(x: 0, y: 0, width: box.width, height: box.height))
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = .shaderRead
    descriptor.storageMode = .shared
    guard let drawn = device.makeTexture(descriptor: descriptor) else { return nil }
    drawn.replace(
      region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data,
      bytesPerRow: width * 4)
    let rect = SIMD4(low.x, low.y, high.x - low.x, high.y - low.y) / scale
    if rotated.count >= 32 { rotated.removeAll() }
    rotated[key] = (texture, drawn, rect)
    return (drawn, rect)
  }

  /// A tiled image's box filled with its tiles by Core Graphics, as WebKit fills a background
  /// image through `CGContextDrawTiledImage` (H200): a texture of the box's target pixels, which
  /// must be whole, and its canvas rectangle. Nil when it can't be.
  func tiledTexture(_ texture: MTLTexture, item: LDTXWebWidgetItem, scale: Float)
    -> (texture: MTLTexture, rect: SIMD4<Float>)?
  {
    guard item.m == (1, 0, 0, 1, 0, 0), let pixels = Self.devicePixels(of: item, scale: scale)
    else { return nil }
    let key = RotatedKey(
      texture: ObjectIdentifier(texture),
      map: [
        item.x, item.y, item.w, item.h, item.gradient.0, item.gradient.1, item.gradient.2,
        item.gradient.3, scale, -1,
      ])
    if let entry = rotated[key], entry.source === texture { return (entry.drawn, entry.rect) }
    let (width, height) = pixels
    guard let image = Self.image(of: texture),
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue),
      let data = context.data
    else { return nil }
    context.interpolationQuality = .high
    // The first tile in the box's target pixels, y up, from the box's bottom left.
    let left = (item.gradient.0 - item.x) * scale
    let tileWidth = item.gradient.2 * scale
    let tileHeight = item.gradient.3 * scale
    let bottom = Float(height) - (item.gradient.1 - item.y) * scale - tileHeight
    context.draw(
      image,
      in: CGRect(
        x: CGFloat(left), y: CGFloat(bottom), width: CGFloat(tileWidth),
        height: CGFloat(tileHeight)), byTiling: true)
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = .shaderRead
    descriptor.storageMode = .shared
    guard let drawn = device.makeTexture(descriptor: descriptor) else { return nil }
    drawn.replace(
      region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data,
      bytesPerRow: width * 4)
    let rect =
      SIMD4(
        (item.x * scale).rounded(), (item.y * scale).rounded(), Float(width), Float(height)) / scale
    if rotated.count >= 32 { rotated.removeAll() }
    rotated[key] = (texture, drawn, rect)
    return (drawn, rect)
  }

  /// `texture`, a premultiplied sRGB RGBA8 image, resampled to `width` by `height`; nil when it
  /// can't be.
  func texture(_ texture: MTLTexture, width: Int, height: Int) -> MTLTexture? {
    if texture.width == width, texture.height == height { return texture }
    let key = Key(texture: ObjectIdentifier(texture), width: width, height: height)
    // The source is kept with its copy, so its identifier is not reused while the entry lives.
    if let entry = textures[key], entry.source === texture { return entry.resampled }
    guard texture.pixelFormat == .rgba8Unorm, texture.storageMode == .shared else { return nil }
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let info =
      CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    var pixels = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
    texture.getBytes(
      &pixels, bytesPerRow: texture.width * 4,
      from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
    guard let provider = CGDataProvider(data: Data(pixels) as CFData),
      let image = CGImage(
        width: texture.width, height: texture.height, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: texture.width * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: space, bitmapInfo: info),
      let data = context.data
    else { return nil }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = .shaderRead
    descriptor.storageMode = .shared
    guard let resampled = device.makeTexture(descriptor: descriptor) else { return nil }
    resampled.replace(
      region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data,
      bytesPerRow: width * 4)
    let bytes = width * height * 4
    if byteCount + bytes > byteLimit {
      textures.removeAll()
      byteCount = 0
    }
    textures[key] = (texture, resampled)
    byteCount += bytes
    return resampled
  }
}
