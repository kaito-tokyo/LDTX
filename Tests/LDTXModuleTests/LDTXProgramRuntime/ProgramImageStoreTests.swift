// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
@testable import LDTXProgramRuntime
import LDTXVideoComposition
import Metal
import Testing
import UniformTypeIdentifiers

@Suite(
  "Program image store", .tags(.medium), .enabled(if: MTLCreateSystemDefaultDevice() != nil))
struct ProgramImageStoreIntegrationTestSuite {
  @Test(
    "LUB-1083: An image becomes full-range BT.709 NV12 with straight alpha",
    arguments: [
      // Opaque sRGB red needs no alpha plane.
      ImageColorCase(alpha: 255, luma: 54, cb: 99, cr: 255, plane: nil),
      // Half-transparent red keeps the color of opaque red.
      ImageColorCase(alpha: 128, luma: 54, cb: 99, cr: 255, plane: 128),
    ])
  func convertsColor(_ testCase: ImageColorCase) throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = try writePNG(
      in: root, width: 6, height: 4, rgba: (255, 0, 0, testCase.alpha))
    let store = ProgramImageStore()
    store.retain([url], owner: "landscape")
    store.waitUntilDecoded()

    guard
      case .nv12Textures(let buffer, let luma, _, let alpha, let kind, _) = try require(
        store.source(for: url))
    else { return }
    expectEqual(
      CVPixelBufferGetPixelFormatType(buffer), kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
    expectEqual(luma.width, 6)
    expectEqual(luma.height, 4)
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let y = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
      .assumingMemoryBound(to: UInt8.self)
    let c = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
      .assumingMemoryBound(to: UInt8.self)
    expectTrue(abs(Int(y[0]) - testCase.luma) <= 1)
    expectTrue(abs(Int(c[0]) - testCase.cb) <= 1)
    expectTrue(abs(Int(c[1]) - testCase.cr) <= 1)
    if let plane = testCase.plane {
      let texture = try require(alpha)
      expectEqual(texture.pixelFormat, .r8Uint)
      expectEqual(kind, .oneComponent8)
      var value: UInt8 = 0
      texture.getBytes(
        &value, bytesPerRow: texture.width, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
      expectTrue(abs(Int(value) - plane) <= 1)
    } else {
      expectTrue(alpha == nil)
      expectTrue(kind == nil)
    }
  }

  @Test(
    "LUB-1083: Decoded images fit the maximum length and keep even sizes",
    arguments: [
      DecodedSizeCase(width: 1920, height: 1080, expected: SIMD2(1920, 1080)),
      DecodedSizeCase(width: 7680, height: 4320, expected: SIMD2(3840, 2160)),
      DecodedSizeCase(width: 3000, height: 6000, expected: SIMD2(1920, 3840)),
      DecodedSizeCase(width: 5, height: 3, expected: SIMD2(4, 2)),
      DecodedSizeCase(width: 1, height: 1, expected: SIMD2(2, 2)),
    ])
  func fitsMaximumLength(_ testCase: DecodedSizeCase) throws {
    let size = try require(
      ProgramImageStore.decodedSize(width: testCase.width, height: testCase.height))
    expectEqual(SIMD2(size.width, size.height), testCase.expected)
  }

  @Test("LUB-1083: A large image is reduced while it is decoded")
  func reducesLargeImage() throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = try writePNG(in: root, width: 7680, height: 8, rgba: (0, 0, 255, 255))
    let store = ProgramImageStore()
    store.retain([url], owner: "landscape")
    store.waitUntilDecoded()
    guard case .nv12Textures(_, let luma, _, _, _, _) = try require(store.source(for: url))
    else { return }
    expectEqual(luma.width, 3840)
    expectEqual(luma.height, 4)
  }

  @Test("LUB-1083: An image that cannot be decoded is never drawn")
  func unreadableImageIsNotDrawn() throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("Broken.png")
    try Data([1, 2, 3]).write(to: url)
    let store = ProgramImageStore()
    store.retain([url], owner: "landscape")
    store.waitUntilDecoded()
    expectTrue(store.source(for: url) == nil)
  }

  @Test("LUB-1083: An image stays decoded while any Canvas draws it")
  func releasesImagesNoCanvasDraws() throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = try writePNG(in: root, width: 4, height: 4, rgba: (0, 255, 0, 255))
    let store = ProgramImageStore()
    store.retain([url], owner: "landscape")
    store.retain([url], owner: "portrait")
    store.waitUntilDecoded()
    expectTrue(store.source(for: url) != nil)
    store.retain([], owner: "landscape")
    expectTrue(store.source(for: url) != nil)
    let queued = store.snapshot()
    store.retain([], owner: "portrait")
    expectTrue(store.source(for: url) == nil)
    expectTrue(queued.source(for: url) != nil)
  }

  struct ImageColorCase: Sendable {
    var alpha: UInt8
    var luma: Int
    var cb: Int
    var cr: Int
    var plane: Int?
  }

  struct DecodedSizeCase: Sendable {
    var width: Int
    var height: Int
    var expected: SIMD2<Int>
  }

  private func makeDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// Writes an sRGB PNG filled with one straight-alpha color.
  private func writePNG(
    in directory: URL, width: Int, height: Int, rgba: (UInt8, UInt8, UInt8, UInt8)
  ) throws -> URL {
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    for index in stride(from: 0, to: pixels.count, by: 4) {
      pixels[index] = rgba.0
      pixels[index + 1] = rgba.1
      pixels[index + 2] = rgba.2
      pixels[index + 3] = rgba.3
    }
    let space = try require(CGColorSpace(name: CGColorSpace.sRGB))
    let provider = try require(CGDataProvider(data: Data(pixels) as CFData))
    let image = try require(
      CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: width * 4, space: space,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let url = directory.appendingPathComponent("Image.png")
    let destination = try require(
      CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    try require(CGImageDestinationFinalize(destination))
    return url
  }
}
