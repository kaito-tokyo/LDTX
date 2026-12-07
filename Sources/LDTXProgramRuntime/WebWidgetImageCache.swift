// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation
import ImageIO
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
