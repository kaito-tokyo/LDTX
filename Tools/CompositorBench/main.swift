// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Compositor benchmark behind Sources/LDTXVideoRendering/docs/canvas-compositor.md: the former
// integer LDTX kernels (A) against prototype designs. Variants are kept as the experiment record.
import CoreVideo
import Foundation
import Metal
import VideoToolbox

let repo = CommandLine.arguments[1]
let benchDir = CommandLine.arguments[2]
let frames = Int(CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : "600")!
let idleMicros = UInt32(CommandLine.arguments.count > 4 ? CommandLine.arguments[4] : "4000")!

let device = MTLCreateSystemDefaultDevice()!
let queue = device.makeCommandQueue()!
print("device:", device.name)

func lib(_ paths: [String]) -> MTLLibrary {
  let src = paths.map { try! String(contentsOfFile: $0, encoding: .utf8) }.joined(separator: "\n")
    .replacingOccurrences(of: "#include <metal_stdlib>", with: "")
    .replacingOccurrences(of: "using namespace metal;", with: "")
  let opts = MTLCompileOptions()
  opts.mathMode = .fast
  return try! device.makeLibrary(
    source: "#include <metal_stdlib>\nusing namespace metal;\n" + src, options: opts)
}
let repoLib = lib(["\(repo)/Resources/LDTX/Metal/VideoCompositorShaders.metal"])
let inputLibSource = "\(repo)/Resources/LDTX/Metal/InputDeviceShaders.metal"
let inputLib = lib([inputLibSource])
let protoLib = lib(["\(benchDir)/proto.metal"])

func cps(_ l: MTLLibrary, _ name: String, _ consts: MTLFunctionConstantValues? = nil)
  -> MTLComputePipelineState
{
  let f =
    consts == nil
    ? l.makeFunction(name: name)! : try! l.makeFunction(name: name, constantValues: consts!)
  return try! device.makeComputePipelineState(function: f)
}

// MARK: Buffers and textures

func makeNV12(_ w: Int, _ h: Int, full: Bool) -> CVPixelBuffer {
  var pb: CVPixelBuffer?
  CVPixelBufferCreate(
    nil, w, h,
    full
      ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
      : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
      as CFDictionary, &pb)
  return pb!
}
func fillNV12(_ pb: CVPixelBuffer, seed: Int) {
  CVPixelBufferLockBaseAddress(pb, [])
  let w = CVPixelBufferGetWidth(pb)
  let h = CVPixelBufferGetHeight(pb)
  let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
  let yb = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
  for r in 0..<h {
    for c in 0..<w {
      let v = 16 + (Int(110 + 100 * sin(Double(c + seed) / 37) * cos(Double(r) / 23)) & 0xff) % 220
      y[r * yb + c] = UInt8(v)
    }
  }
  let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
  let ub = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
  for r in 0..<(h / 2) {
    for c in 0..<(w / 2) {
      uv[r * ub + 2 * c] = UInt8(128 + Int(60 * sin(Double(c) / 17 + Double(seed))))
      uv[r * ub + 2 * c + 1] = UInt8(128 + Int(60 * cos(Double(r) / 13)))
    }
  }
  CVPixelBufferUnlockBaseAddress(pb, [])
}
func plane(_ pb: CVPixelBuffer, _ i: Int, _ fmt: MTLPixelFormat) -> MTLTexture {
  let s = CVPixelBufferGetIOSurface(pb)!.takeUnretainedValue()
  let d = MTLTextureDescriptor.texture2DDescriptor(
    pixelFormat: fmt, width: CVPixelBufferGetWidthOfPlane(pb, i),
    height: CVPixelBufferGetHeightOfPlane(pb, i), mipmapped: false)
  d.usage = [.shaderRead, .shaderWrite]
  return device.makeTexture(descriptor: d, iosurface: s, plane: i)!
}
func tex(
  _ fmt: MTLPixelFormat, _ w: Int, _ h: Int, fill: (Int, Int) -> [UInt8], bpp: Int,
  usage: MTLTextureUsage = [.shaderRead]
) -> MTLTexture {
  let d = MTLTextureDescriptor.texture2DDescriptor(
    pixelFormat: fmt, width: w, height: h, mipmapped: false)
  d.usage = usage
  d.storageMode = .shared
  let t = device.makeTexture(descriptor: d)!
  var bytes = [UInt8](repeating: 0, count: w * h * bpp)
  for r in 0..<h {
    for c in 0..<w {
      let px = fill(c, r)
      for k in 0..<bpp { bytes[(r * w + c) * bpp + k] = px[k] }
    }
  }
  t.replace(
    region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: bytes, bytesPerRow: w * bpp)
  return t
}

let camGame = makeNV12(1920, 1080, full: false)
fillNV12(camGame, seed: 1)
let camWeb = makeNV12(1920, 1080, full: false)
fillNV12(camWeb, seed: 7)
// r16Float mask 256x144: a soft ellipse.
let maskTex: MTLTexture = {
  let w = 256
  let h = 144
  let d = MTLTextureDescriptor.texture2DDescriptor(
    pixelFormat: .r16Float, width: w, height: h, mipmapped: false)
  d.usage = .shaderRead
  let t = device.makeTexture(descriptor: d)!
  var v = [Float16](repeating: 0, count: w * h)
  for r in 0..<h {
    for c in 0..<w {
      let dx = (Double(c) - 128) / 70
      let dy = (Double(r) - 80) / 70
      v[r * w + c] = Float16(max(0, min(1, (1.2 - (dx * dx + dy * dy)) * 3)))
    }
  }
  t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: v, bytesPerRow: w * 2)
  return t
}()
func overlay(_ w: Int, _ h: Int) -> (MTLTexture, MTLTexture) {
  let color = tex(
    .b5g6r5Unorm, w, h,
    fill: { c, r in
      let v = UInt16(((c / 8) & 31) << 11 | ((r / 4) & 63) << 5 | 20)
      return [UInt8(v & 0xff), UInt8(v >> 8)]
    }, bpp: 2)
  let alpha = tex(
    .r8Unorm, w, h,
    fill: { c, r in [UInt8(((c / 6 + r / 6) % 3 == 0) ? 255 : ((c + r) % 7 == 0 ? 128 : 0))] },
    bpp: 1)
  return (color, alpha)
}
let clock = overlay(320, 96)
let label = overlay(678, 120)

// MARK: Layouts

struct Rect { var x0, y0, x1, y1: Int }
enum Kind {
  case solid(SIMD4<Float>)
  case camera(CVPixelBuffer, mask: Bool, crop: SIMD4<Float>)
  case overlay((MTLTexture, MTLTexture))
}
struct Item {
  var kind: Kind
  var dst: Rect
}

let umireon = SIMD4<Float>(0.372, 0.698, 0.796, 1)
func layout(portrait: Bool) -> (Int, Int, [Item]) {
  if !portrait {
    return (
      1920, 1080,
      [
        Item(kind: .solid(umireon), dst: Rect(x0: 0, y0: 0, x1: 1920, y1: 1080)),
        Item(
          kind: .camera(camGame, mask: false, crop: [0, 0, 1, 1]),
          dst: Rect(x0: 0, y0: 0, x1: 1600, y1: 900)),
        Item(
          kind: .camera(camWeb, mask: true, crop: [0.25, 0, 0.5, 1]),
          dst: Rect(x0: 1440, y0: 540, x1: 1920, y1: 1080)),
        Item(kind: .overlay(clock), dst: Rect(x0: 1580, y0: 20, x1: 1900, y1: 116)),
        Item(kind: .overlay(label), dst: Rect(x0: 20, y0: 940, x1: 698, y1: 1060)),
      ]
    )
  }
  return (
    1080, 1920,
    [
      Item(kind: .solid(umireon), dst: Rect(x0: 0, y0: 0, x1: 1080, y1: 1920)),
      Item(
        kind: .camera(camGame, mask: false, crop: [0.2, 0, 0.6, 1]),
        dst: Rect(x0: 0, y0: 0, x1: 1080, y1: 1012)),
      Item(
        kind: .camera(camWeb, mask: true, crop: [0.2, 0, 0.6, 1]),
        dst: Rect(x0: 0, y0: 1012, x1: 1080, y1: 1920)),
      Item(kind: .overlay(clock), dst: Rect(x0: 740, y0: 20, x1: 1060, y1: 116)),
      Item(kind: .overlay(label), dst: Rect(x0: 20, y0: 1780, x1: 698, y1: 1900)),
    ]
  )
}

func rgbToFullYUV(_ c: SIMD4<Float>) -> SIMD4<Float> {
  let y = c.x * 0.2126 + c.y * 0.7152 + c.z * 0.0722
  return [y, 0.5 + (c.z - y) / 1.8556, 0.5 + (c.x - y) / 1.5748, c.w]
}

// MARK: Variant A (current kernels, unchanged structure)

func dispatch(_ e: MTLComputeCommandEncoder, _ p: MTLComputePipelineState, _ w: Int, _ h: Int) {
  let tw = p.threadExecutionWidth
  e.dispatchThreads(
    MTLSize(width: w, height: h, depth: 1),
    threadsPerThreadgroup: MTLSize(
      width: tw, height: max(1, p.maxTotalThreadsPerThreadgroup / tw), depth: 1))
}
var inputPipelineCache: [String: (MTLComputePipelineState, MTLComputePipelineState)] = [:]
func inputPipelines(mask: Bool, crop: SIMD4<Float>) -> (
  MTLComputePipelineState, MTLComputePipelineState
) {
  let key = "\(mask)\(crop)"
  if let p = inputPipelineCache[key] { return p }
  let cv = MTLFunctionConstantValues()
  var uv0 = SIMD2<Float>(crop.x, crop.y)
  var sc = SIMD2<Float>(crop.z, crop.w)
  var range: UInt32 = 1
  cv.setConstantValue(&uv0, type: .float2, index: 0)
  cv.setConstantValue(&sc, type: .float2, index: 1)
  cv.setConstantValue(&range, type: .uint, index: 2)
  let stem = mask ? "inputNv12Device0RawMask" : "inputNv12Device0"
  let p = (cps(inputLib, "\(stem)LumaKernel", cv), cps(inputLib, "\(stem)ChromaKernel", cv))
  inputPipelineCache[key] = p
  return p
}
let clearY = cps(repoLib, "clearLumaKernel")
let clearC = cps(repoLib, "clearChromaKernel")
let solidY = cps(repoLib, "solidColorLumaKernel")
let solidC = cps(repoLib, "solidColorChromaKernel")
let rtY = cps(repoLib, "retainedTextureLumaAlphaKernel")
let rtC = cps(repoLib, "retainedTextureChromaAlphaKernel")
let previewK = cps(repoLib, "previewNV12ToBGRAKernel")

func encodeA(
  _ cb: MTLCommandBuffer, _ items: [Item], outY: MTLTexture, outC: MTLTexture, w: Int, h: Int
) {
  let ce = cb.makeComputeCommandEncoder()!
  ce.setTexture(outY, index: 0)
  ce.setTexture(outC, index: 1)
  ce.setComputePipelineState(clearY)
  dispatch(ce, clearY, w, h)
  ce.setComputePipelineState(clearC)
  dispatch(ce, clearC, w / 2, h / 2)
  ce.endEncoding()
  for it in items {
    let e = cb.makeComputeCommandEncoder()!
    e.setTexture(outY, index: 0)
    e.setTexture(outC, index: 1)
    let d = it.dst
    var off = SIMD2<UInt32>(UInt32(d.x0), UInt32(d.y0))
    var coff = SIMD2<UInt32>(UInt32((d.x0 + 1) / 2), UInt32((d.y0 + 1) / 2))
    let yw = d.x1 - d.x0
    let yh = d.y1 - d.y0
    let cw = (d.x1 + 1) / 2 - (d.x0 + 1) / 2
    let ch = (d.y1 + 1) / 2 - (d.y0 + 1) / 2
    switch it.kind {
    case .solid(let c):
      let yuv = rgbToFullYUV(c)
      var l = UInt32(yuv.x * 255 + 0.5)
      var cc = SIMD2<UInt32>(UInt32(yuv.y * 255 + 0.5), UInt32(yuv.z * 255 + 0.5))
      e.setComputePipelineState(solidY)
      e.setBytes(&off, length: 8, index: 2)
      e.setBytes(&l, length: 4, index: 6)
      dispatch(e, solidY, yw, yh)
      e.setComputePipelineState(solidC)
      e.setBytes(&coff, length: 8, index: 2)
      e.setBytes(&cc, length: 8, index: 6)
      dispatch(e, solidC, cw, ch)
    case .camera(let pb, let mask, let crop):
      let (py, pc) = inputPipelines(mask: mask, crop: crop)
      e.setTexture(plane(pb, 0, .r8Uint), index: 2)
      e.setTexture(plane(pb, 1, .rg8Uint), index: 3)
      if mask { e.setTexture(maskTex, index: 4) }
      e.setComputePipelineState(py)
      e.setBytes(&off, length: 8, index: 2)
      dispatch(e, py, yw, yh)
      e.setComputePipelineState(pc)
      e.setBytes(&coff, length: 8, index: 2)
      dispatch(e, pc, cw, ch)
    case .overlay(let (color, alpha)):
      var origin = SIMD2<Float>(0, 0)
      var scale = SIMD2<Float>(1, 1)
      var dOrigin = SIMD2<UInt32>(UInt32(d.x0), UInt32(d.y0))
      var dSize = SIMD2<UInt32>(UInt32(yw), UInt32(yh))
      e.setTexture(color, index: 2)
      e.setTexture(alpha, index: 3)
      e.setBytes(&origin, length: 8, index: 5)
      e.setBytes(&scale, length: 8, index: 6)
      e.setComputePipelineState(rtY)
      e.setBytes(&off, length: 8, index: 2)
      dispatch(e, rtY, yw, yh)
      e.setComputePipelineState(rtC)
      e.setBytes(&dOrigin, length: 8, index: 2)
      e.setBytes(&dSize, length: 8, index: 3)
      e.setBytes(&coff, length: 8, index: 4)
      dispatch(e, rtC, cw, ch)
    }
    e.endEncoding()
  }
}

// MARK: Shared layer table for B and C

struct LayerGPU {
  var dst: SIMD4<Int32>
  var uv0: SIMD2<Float>
  var uvScale: SIMD2<Float>
  var color: SIMD4<Float>
  var kind: UInt32
  var slot: UInt32
  var videoRange: UInt32
  var pad: UInt32
}
struct Bound {
  var layers: [LayerGPU]
  var camY: [MTLTexture]
  var camC: [MTLTexture]
  var masks: [MTLTexture]
  var ovC: [MTLTexture]
  var ovA: [MTLTexture]
}
func bindLayers(_ items: [Item]) -> Bound {
  var b = Bound(layers: [], camY: [], camC: [], masks: [], ovC: [], ovA: [])
  for it in items {
    let d = SIMD4<Int32>(Int32(it.dst.x0), Int32(it.dst.y0), Int32(it.dst.x1), Int32(it.dst.y1))
    switch it.kind {
    case .solid(let c):
      let y = rgbToFullYUV(c)
      b.layers.append(
        LayerGPU(
          dst: d, uv0: .zero, uvScale: .one, color: [y.x, y.y - 0.5, y.z - 0.5, y.w], kind: 0,
          slot: 0, videoRange: 0, pad: 0))
    case .camera(let pb, let mask, let crop):
      let slot = UInt32(b.camY.count)
      b.camY.append(plane(pb, 0, .r8Unorm))
      b.camC.append(plane(pb, 1, .rg8Unorm))
      b.masks.append(maskTex)
      b.layers.append(
        LayerGPU(
          dst: d, uv0: [crop.x, crop.y], uvScale: [crop.z, crop.w], color: .zero,
          kind: mask ? 2 : 1, slot: slot, videoRange: 1, pad: 0))
    case .overlay(let (c, a)):
      let slot: UInt32
      if let existing = b.ovC.firstIndex(where: { $0 === c }) {
        slot = UInt32(existing)
      } else {
        slot = UInt32(b.ovC.count)
        b.ovC.append(c)
        b.ovA.append(a)
      }
      b.layers.append(
        LayerGPU(
          dst: d, uv0: .zero, uvScale: .one, color: .zero, kind: 3, slot: slot, videoRange: 0,
          pad: 0))
    }
  }
  return b
}
func setArray(_ textures: [MTLTexture], base: Int, set: (MTLTexture, Int) -> Void) {
  for (i, t) in textures.enumerated() { set(t, base + i) }
}

let fusedK = cps(protoLib, "fusedNV12Kernel")
func encodeB(_ cb: MTLCommandBuffer, _ b: Bound, outY: MTLTexture, outC: MTLTexture, w: Int, h: Int)
{
  let e = cb.makeComputeCommandEncoder()!
  e.setComputePipelineState(fusedK)
  e.setTexture(outY, index: 0)
  e.setTexture(outC, index: 1)
  setArray(b.camY, base: 2) { e.setTexture($0, index: $1) }
  setArray(b.camC, base: 6) { e.setTexture($0, index: $1) }
  setArray(b.masks, base: 10) { e.setTexture($0, index: $1) }
  setArray(b.ovC, base: 14) { e.setTexture($0, index: $1) }
  setArray(b.ovA, base: 18) { e.setTexture($0, index: $1) }
  var layers = b.layers
  var n = UInt32(layers.count)
  e.setBytes(&layers, length: MemoryLayout<LayerGPU>.stride * layers.count, index: 0)
  e.setBytes(&n, length: 4, index: 1)
  let tw = fusedK.threadExecutionWidth
  e.dispatchThreads(
    MTLSize(width: w / 2, height: h / 2, depth: 1),
    threadsPerThreadgroup: MTLSize(
      width: tw, height: max(1, fusedK.maxTotalThreadsPerThreadgroup / tw / 2), depth: 1))
  e.endEncoding()
}

func makeRenderPSO(_ fragment: String, _ format: MTLPixelFormat) -> MTLRenderPipelineState {
  let d = MTLRenderPipelineDescriptor()
  d.vertexFunction = protoLib.makeFunction(name: "layerQuadVertex")
  d.fragmentFunction = protoLib.makeFunction(name: fragment)
  let ca = d.colorAttachments[0]!
  ca.pixelFormat = format
  ca.isBlendingEnabled = true
  ca.rgbBlendOperation = .add
  ca.alphaBlendOperation = .add
  ca.sourceRGBBlendFactor = .sourceAlpha
  ca.destinationRGBBlendFactor = .oneMinusSourceAlpha
  ca.sourceAlphaBlendFactor = .one
  ca.destinationAlphaBlendFactor = .oneMinusSourceAlpha
  return try! device.makeRenderPipelineState(descriptor: d)
}
let renderPSO = makeRenderPSO("layerFragment", .rgba16Float)
let renderPSO10 = makeRenderPSO("layerFragmentOffset", .rgb10a2Unorm)
let renderPSOLinear = makeRenderPSO("layerFragmentLinear", .rgba16Float)
let packK = cps(protoLib, "packCanvasNV12Kernel")
var canvases: [String: MTLTexture] = [:]
func canvas(_ w: Int, _ h: Int, _ f: MTLPixelFormat = .rgba16Float) -> MTLTexture {
  if let c = canvases["\(w)x\(h)\(f.rawValue)"] { return c }
  let d = MTLTextureDescriptor.texture2DDescriptor(
    pixelFormat: f, width: w, height: h, mipmapped: false)
  d.usage = [.renderTarget, .shaderRead]
  d.storageMode = .private
  let c = device.makeTexture(descriptor: d)!
  canvases["\(w)x\(h)\(f.rawValue)"] = c
  return c
}
func encodeC(
  _ cb: MTLCommandBuffer, _ b: Bound, outY: MTLTexture, outC: MTLTexture, w: Int, h: Int,
  preview: MTLTexture? = nil, tenBit: Bool = false, instanced: Bool = false, linear: Bool = false
) {
  let cv = canvas(w, h, tenBit ? .rgb10a2Unorm : .rgba16Float)
  let rp = MTLRenderPassDescriptor()
  rp.colorAttachments[0].texture = cv
  rp.colorAttachments[0].loadAction = .clear
  rp.colorAttachments[0].clearColor = MTLClearColor(
    red: 0, green: tenBit ? 0.5 : 0, blue: tenBit ? 0.5 : 0, alpha: 1)
  rp.colorAttachments[0].storeAction = .store
  let r = cb.makeRenderCommandEncoder(descriptor: rp)!
  r.setRenderPipelineState(linear ? renderPSOLinear : (tenBit ? renderPSO10 : renderPSO))
  var layers = b.layers
  var size = SIMD2<Float>(Float(w), Float(h))
  r.setVertexBytes(&layers, length: MemoryLayout<LayerGPU>.stride * layers.count, index: 0)
  r.setVertexBytes(&size, length: 8, index: 1)
  r.setFragmentBytes(&layers, length: MemoryLayout<LayerGPU>.stride * layers.count, index: 0)
  setArray(b.camY, base: 0) { r.setFragmentTexture($0, index: $1) }
  setArray(b.camC, base: 4) { r.setFragmentTexture($0, index: $1) }
  setArray(b.masks, base: 8) { r.setFragmentTexture($0, index: $1) }
  setArray(b.ovC, base: 12) { r.setFragmentTexture($0, index: $1) }
  setArray(b.ovA, base: 16) { r.setFragmentTexture($0, index: $1) }
  if instanced {
    r.drawPrimitives(
      type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: layers.count)
  } else {
    for i in 0..<layers.count {
      r.drawPrimitives(
        type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 1, baseInstance: i)
    }
  }
  r.endEncoding()
  let e = cb.makeComputeCommandEncoder()!
  let packK =
    linear
    ? packLinearPreviewK : (tenBit ? packOffsetPreviewK : (preview == nil ? packK : packPreviewK))
  e.setComputePipelineState(packK)
  e.setTexture(cv, index: 0)
  e.setTexture(outY, index: 1)
  e.setTexture(outC, index: 2)
  if let preview { e.setTexture(preview, index: 3) }
  let tw = packK.threadExecutionWidth
  e.dispatchThreads(
    MTLSize(width: w / 2, height: h / 2, depth: 1),
    threadsPerThreadgroup: MTLSize(
      width: tw, height: max(1, packK.maxTotalThreadsPerThreadgroup / tw / 2), depth: 1))
  e.endEncoding()
}

// MARK: Measurement

struct Stats {
  var gpu: [Double] = []
  var cpu: [Double] = []
}
func median(_ a: [Double]) -> Double { a.sorted()[a.count / 2] }
func p95(_ a: [Double]) -> Double { a.sorted()[a.count * 95 / 100] }

func run(
  _ name: String, portrait: Bool,
  encode: (MTLCommandBuffer, MTLTexture, MTLTexture, Int, Int) -> Void, out: CVPixelBuffer
) -> Stats {
  let (w, h, _) = layout(portrait: portrait)
  var st = Stats()
  for i in 0..<(frames + 30) {
    let outY = plane(out, 0, name == "A" ? .r8Uint : .r8Unorm)
    let outC = plane(out, 1, name == "A" ? .rg8Uint : .rg8Unorm)
    let t0 = DispatchTime.now().uptimeNanoseconds
    let cb = queue.makeCommandBuffer()!
    encode(cb, outY, outC, w, h)
    cb.commit()
    let t1 = DispatchTime.now().uptimeNanoseconds
    cb.waitUntilCompleted()
    if i >= 30 {
      st.gpu.append((cb.gpuEndTime - cb.gpuStartTime) * 1000)
      st.cpu.append(Double(t1 - t0) / 1e6)
    }
    usleep(idleMicros)
  }
  return st
}

var outputs: [String: CVPixelBuffer] = [:]
for portrait in [false, true] {
  let (w, h, items) = layout(portrait: portrait)
  let bound = bindLayers(items)
  let tag = portrait ? "portrait " : "landscape"
  let outA = makeNV12(w, h, full: true)
  let outB = makeNV12(w, h, full: false)
  let outC = makeNV12(w, h, full: false)
  let a = run(
    "A", portrait: portrait,
    encode: { cb, y, c, w, h in encodeA(cb, items, outY: y, outC: c, w: w, h: h) }, out: outA)
  let b = run(
    "B", portrait: portrait,
    encode: { cb, y, c, w, h in encodeB(cb, bound, outY: y, outC: c, w: w, h: h) }, out: outB)
  let cc = run(
    "C", portrait: portrait,
    encode: { cb, y, c, w, h in encodeC(cb, bound, outY: y, outC: c, w: w, h: h) }, out: outC)
  for (n, s) in [("A current", a), ("B fused  ", b), ("C canvas ", cc)] {
    print(
      String(
        format: "%@ %@  GPU median %.3f ms  p95 %.3f ms   CPU encode median %.3f ms", tag, n,
        median(s.gpu), p95(s.gpu), median(s.cpu)))
  }
  outputs["A\(portrait)"] = outA
  outputs["B\(portrait)"] = outB
  outputs["C\(portrait)"] = outC
}

// A's output still needs the full-to-video range conversion that the encoder now performs.
do {
  var session: VTPixelTransferSession?
  VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
  let src = outputs["Afalse"]!
  let dst = makeNV12(1920, 1080, full: false)
  var wall: [Double] = []
  for i in 0..<(frames + 30) {
    let t0 = DispatchTime.now().uptimeNanoseconds
    VTPixelTransferSessionTransferImage(session!, from: src, to: dst)
    if i >= 30 { wall.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6) }
  }
  print(
    String(
      format: "A extra: VTPixelTransfer full->video 1080p  wall median %.3f ms  p95 %.3f ms",
      median(wall), p95(wall)))
}

// Preview conversion (current separate pass) for reference.
do {
  let d = MTLTextureDescriptor.texture2DDescriptor(
    pixelFormat: .bgra8Unorm, width: 960, height: 540, mipmapped: false)
  d.usage = [.shaderWrite, .shaderRead]
  d.storageMode = .private
  let bgra = device.makeTexture(descriptor: d)!
  var g: [Double] = []
  for i in 0..<(frames + 30) {
    let cb = queue.makeCommandBuffer()!
    let e = cb.makeComputeCommandEncoder()!
    e.setComputePipelineState(previewK)
    e.setTexture(plane(outputs["Afalse"]!, 0, .r8Uint), index: 0)
    e.setTexture(plane(outputs["Afalse"]!, 1, .rg8Uint), index: 1)
    e.setTexture(bgra, index: 2)
    dispatch(e, previewK, 960, 540)
    e.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()
    if i >= 30 { g.append((cb.gpuEndTime - cb.gpuStartTime) * 1000) }
  }
  print(String(format: "preview NV12->BGRA 960x540  GPU median %.3f ms", median(g)))
}

// Fidelity: compare B and C to A after converting A to video range in float.
func readPlanes(_ pb: CVPixelBuffer) -> ([UInt8], [UInt8], Int, Int) {
  CVPixelBufferLockBaseAddress(pb, .readOnly)
  defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
  let w = CVPixelBufferGetWidth(pb)
  let h = CVPixelBufferGetHeight(pb)
  var y = [UInt8](repeating: 0, count: w * h)
  var c = [UInt8](repeating: 0, count: w * h / 2)
  let yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
  let yb = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
  let cp = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
  let cbpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
  for r in 0..<h { for x in 0..<w { y[r * w + x] = yp[r * yb + x] } }
  for r in 0..<(h / 2) { for x in 0..<w { c[r * w + x] = cp[r * cbpr + x] } }
  return (y, c, w, h)
}
for portrait in [false, true] {
  let (ya, ca, w, h) = readPlanes(outputs["A\(portrait)"]!)
  for v in ["B", "C"] {
    let (yv, cv, _, _) = readPlanes(outputs["\(v)\(portrait)"]!)
    var se = 0.0
    var maxd = 0.0
    var sec = 0.0
    for i in 0..<(w * h) {
      let ref = 16 + Double(ya[i]) * 219 / 255
      let d = Double(yv[i]) - ref
      se += d * d
      maxd = max(maxd, abs(d))
    }
    for i in 0..<(w * h / 2) {
      let ref = 128 + (Double(ca[i]) - 128) * 224 / 255
      let d = Double(cv[i]) - ref
      sec += d * d
    }
    print(
      String(
        format: "%@ %@ vs A: luma RMSE %.2f (max %.0f)  chroma RMSE %.2f",
        portrait ? "portrait " : "landscape", v, (se / Double(w * h)).squareRoot(), maxd,
        (sec / Double(w * h / 2)).squareRoot()))
  }
}

// MARK: Iteration 2

print("--- iteration 2 ---")
let fused2PreviewFloat = cps(protoLib, "fused2PreviewFloatKernel")
let packPreviewK = cps(protoLib, "packCanvasNV12PreviewKernel")
let packOffsetPreviewK = cps(protoLib, "packCanvasOffsetPreviewKernel")
let packLinearPreviewK = cps(protoLib, "packLinearPreviewKernel")
let fused2 = cps(protoLib, "fused2Kernel")
let fused2Half = cps(protoLib, "fused2HalfKernel")
let fused2Preview = cps(protoLib, "fused2PreviewKernel")
let tilePSO: MTLRenderPipelineState = {
  let d = MTLTileRenderPipelineDescriptor()
  d.tileFunction = protoLib.makeFunction(name: "packTileKernel")!
  d.colorAttachments[0].pixelFormat = .rgba16Float
  d.threadgroupSizeMatchesTileSize = true
  return try! device.makeRenderPipelineState(tileDescriptor: d, options: [], reflection: nil)
}()
func previewTex(_ w: Int, _ h: Int) -> MTLTexture {
  let d = MTLTextureDescriptor.texture2DDescriptor(
    pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
  d.usage = [.shaderWrite, .shaderRead]
  d.storageMode = .private
  return device.makeTexture(descriptor: d)!
}
var memorylessCanvases: [String: MTLTexture] = [:]
func memorylessCanvas(_ w: Int, _ h: Int) -> MTLTexture {
  if let c = memorylessCanvases["\(w)x\(h)"] { return c }
  let d = MTLTextureDescriptor.texture2DDescriptor(
    pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
  d.usage = [.renderTarget]
  d.storageMode = .memoryless
  let c = device.makeTexture(descriptor: d)!
  memorylessCanvases["\(w)x\(h)"] = c
  return c
}

func encodeFused(
  _ cb: MTLCommandBuffer, _ p: MTLComputePipelineState, _ b: Bound, outY: MTLTexture,
  outC: MTLTexture, preview: MTLTexture?, w: Int, h: Int
) {
  let e = cb.makeComputeCommandEncoder()!
  e.setComputePipelineState(p)
  e.setTexture(outY, index: 0)
  e.setTexture(outC, index: 1)
  setArray(b.camY, base: 2) { e.setTexture($0, index: $1) }
  setArray(b.camC, base: 6) { e.setTexture($0, index: $1) }
  setArray(b.masks, base: 10) { e.setTexture($0, index: $1) }
  setArray(b.ovC, base: 14) { e.setTexture($0, index: $1) }
  setArray(b.ovA, base: 18) { e.setTexture($0, index: $1) }
  if let preview { e.setTexture(preview, index: 22) }
  var layers = b.layers
  var n = UInt32(layers.count)
  e.setBytes(&layers, length: MemoryLayout<LayerGPU>.stride * layers.count, index: 0)
  e.setBytes(&n, length: 4, index: 1)
  let tw = p.threadExecutionWidth
  e.dispatchThreads(
    MTLSize(width: w / 2, height: h / 2, depth: 1),
    threadsPerThreadgroup: MTLSize(
      width: tw, height: max(1, p.maxTotalThreadsPerThreadgroup / tw / 2), depth: 1))
  e.endEncoding()
}
func encodeTile(
  _ cb: MTLCommandBuffer, _ b: Bound, outY: MTLTexture, outC: MTLTexture, preview: MTLTexture?,
  w: Int, h: Int
) {
  let rp = MTLRenderPassDescriptor()
  rp.colorAttachments[0].texture = memorylessCanvas(w, h)
  rp.colorAttachments[0].loadAction = .clear
  rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
  rp.colorAttachments[0].storeAction = .dontCare
  rp.tileWidth = 32
  rp.tileHeight = 32
  let r = cb.makeRenderCommandEncoder(descriptor: rp)!
  r.setRenderPipelineState(renderPSO)
  var layers = b.layers
  var size = SIMD2<Float>(Float(w), Float(h))
  r.setVertexBytes(&layers, length: MemoryLayout<LayerGPU>.stride * layers.count, index: 0)
  r.setVertexBytes(&size, length: 8, index: 1)
  r.setFragmentBytes(&layers, length: MemoryLayout<LayerGPU>.stride * layers.count, index: 0)
  setArray(b.camY, base: 0) { r.setFragmentTexture($0, index: $1) }
  setArray(b.camC, base: 4) { r.setFragmentTexture($0, index: $1) }
  setArray(b.masks, base: 8) { r.setFragmentTexture($0, index: $1) }
  setArray(b.ovC, base: 12) { r.setFragmentTexture($0, index: $1) }
  setArray(b.ovA, base: 16) { r.setFragmentTexture($0, index: $1) }
  for i in 0..<layers.count {
    r.drawPrimitives(
      type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 1, baseInstance: i)
  }
  r.setRenderPipelineState(tilePSO)
  r.setTileTexture(outY, index: 0)
  r.setTileTexture(outC, index: 1)
  var wp: UInt32 = preview == nil ? 0 : 1
  r.setTileTexture(preview ?? outY, index: 2)
  r.setTileBytes(&wp, length: 4, index: 0)
  r.dispatchThreadsPerTile(MTLSize(width: 32, height: 32, depth: 1))
  r.endEncoding()
}
func encodePreviewA(_ cb: MTLCommandBuffer, y: MTLTexture, c: MTLTexture, preview: MTLTexture) {
  let e = cb.makeComputeCommandEncoder()!
  e.setComputePipelineState(previewK)
  e.setTexture(y, index: 0)
  e.setTexture(c, index: 1)
  e.setTexture(preview, index: 2)
  dispatch(e, previewK, preview.width, preview.height)
  e.endEncoding()
}

func stressLayout(portrait: Bool) -> (Int, Int, [Item]) {
  var (w, h, items) = layout(portrait: portrait)
  for i in 0..<20 {
    let x = (i * 173) % (w - 220)
    let y = (i * 97) % (h - 70)
    items.append(
      Item(
        kind: .overlay(i % 2 == 0 ? clock : label), dst: Rect(x0: x, y0: y, x1: x + 200, y1: y + 60)
      ))
  }
  _ = (w, h)
  return (w, h, items)
}

func run2(
  _ fmtUint: Bool, w: Int, h: Int, out: CVPixelBuffer,
  encode: (MTLCommandBuffer, MTLTexture, MTLTexture) -> Void
) -> Stats {
  var st = Stats()
  let outY = plane(out, 0, fmtUint ? .r8Uint : .r8Unorm)
  let outC = plane(out, 1, fmtUint ? .rg8Uint : .rg8Unorm)
  for i in 0..<(frames + 30) {
    let t0 = DispatchTime.now().uptimeNanoseconds
    let cb = queue.makeCommandBuffer()!
    encode(cb, outY, outC)
    cb.commit()
    let t1 = DispatchTime.now().uptimeNanoseconds
    cb.waitUntilCompleted()
    if i >= 30 {
      st.gpu.append((cb.gpuEndTime - cb.gpuStartTime) * 1000)
      st.cpu.append(Double(t1 - t0) / 1e6)
    }
    usleep(idleMicros)
  }
  return st
}

var outputs2: [String: CVPixelBuffer] = [:]
for (lname, lay) in [("normal", layout), ("stress", stressLayout)]
  as [(String, (Bool) -> (Int, Int, [Item]))]
{
  for portrait in [false, true] {
    let (w, h, items) = lay(portrait)
    let b = bindLayers(items)
    let pv = previewTex(w / 2, h / 2)
    let tag = "\(lname) \(portrait ? "portrait " : "landscape") L=\(items.count)"
    var results: [(String, Stats)] = []
    let oA = makeNV12(w, h, full: true)
    results.append(
      (
        "A  current + preview pass   ",
        run2(true, w: w, h: h, out: oA) { cb, y, c in
          encodeA(cb, items, outY: y, outC: c, w: w, h: h)
          encodePreviewA(cb, y: y, c: c, preview: pv)
        }
      ))
    let oB = makeNV12(w, h, full: false)
    results.append(
      (
        "B2 fused float + preview pass",
        run2(false, w: w, h: h, out: oB) { cb, y, c in
          encodeFused(cb, fused2, b, outY: y, outC: c, preview: nil, w: w, h: h)
          encodePreviewA(cb, y: plane(oA, 0, .r8Uint), c: plane(oA, 1, .rg8Uint), preview: pv)
        }
      ))
    let oBH = makeNV12(w, h, full: false)
    results.append(
      (
        "BH fused half + preview pass ",
        run2(false, w: w, h: h, out: oBH) { cb, y, c in
          encodeFused(cb, fused2Half, b, outY: y, outC: c, preview: nil, w: w, h: h)
          encodePreviewA(cb, y: plane(oA, 0, .r8Uint), c: plane(oA, 1, .rg8Uint), preview: pv)
        }
      ))
    let oBP = makeNV12(w, h, full: false)
    results.append(
      (
        "BP fused half, preview inline",
        run2(false, w: w, h: h, out: oBP) { cb, y, c in
          encodeFused(cb, fused2Preview, b, outY: y, outC: c, preview: pv, w: w, h: h)
        }
      ))
    let oC = makeNV12(w, h, full: false)
    let oBF = makeNV12(w, h, full: false)
    results.append(
      (
        "BF fused float, preview inline",
        run2(false, w: w, h: h, out: oBF) { cb, y, c in
          encodeFused(cb, fused2PreviewFloat, b, outY: y, outC: c, preview: pv, w: w, h: h)
        }
      ))
    let oCP = makeNV12(w, h, full: false)
    results.append(
      (
        "CP canvas + pack w/ preview  ",
        run2(false, w: w, h: h, out: oCP) { cb, y, c in
          encodeC(cb, b, outY: y, outC: c, w: w, h: h, preview: pv)
        }
      ))
    let oCI = makeNV12(w, h, full: false)
    results.append(
      (
        "CI canvas, 1 instanced draw  ",
        run2(false, w: w, h: h, out: oCI) { cb, y, c in
          encodeC(cb, b, outY: y, outC: c, w: w, h: h, preview: pv, instanced: true)
        }
      ))
    let oC10 = makeNV12(w, h, full: false)
    results.append(
      (
        "C10 10-bit canvas, instanced ",
        run2(false, w: w, h: h, out: oC10) { cb, y, c in
          encodeC(cb, b, outY: y, outC: c, w: w, h: h, preview: pv, tenBit: true, instanced: true)
        }
      ))
    let oCL = makeNV12(w, h, full: false)
    results.append(
      (
        "CL linear-light RGB canvas   ",
        run2(false, w: w, h: h, out: oCL) { cb, y, c in
          encodeC(cb, b, outY: y, outC: c, w: w, h: h, preview: pv, linear: true)
        }
      ))
    outputs2["\(lname)\(portrait)CL"] = oCL
    results.append(
      (
        "C  canvas + pack (no preview)",
        run2(false, w: w, h: h, out: oC) { cb, y, c in encodeC(cb, b, outY: y, outC: c, w: w, h: h)
        }
      ))
    let oT = makeNV12(w, h, full: false)
    results.append(
      (
        "CT tile canvas, preview inline",
        run2(false, w: w, h: h, out: oT) { cb, y, c in
          encodeTile(cb, b, outY: y, outC: c, preview: pv, w: w, h: h)
        }
      ))
    for (n, s) in results {
      print(
        String(
          format: "%@ %@ GPU med %.3f p95 %.3f | CPU enc med %.3f", tag, n, median(s.gpu),
          p95(s.gpu), median(s.cpu)))
    }
    outputs2["\(lname)\(portrait)A"] = oA
    outputs2["\(lname)\(portrait)B"] = oB
    outputs2["\(lname)\(portrait)BH"] = oBH
    outputs2["\(lname)\(portrait)BP"] = oBP
    outputs2["\(lname)\(portrait)T"] = oT
    outputs2["\(lname)\(portrait)C"] = oC
    outputs2["\(lname)\(portrait)BF"] = oBF
    outputs2["\(lname)\(portrait)CP"] = oCP
    outputs2["\(lname)\(portrait)CI"] = oCI
    outputs2["\(lname)\(portrait)C10"] = oC10
  }
}
for lname in ["normal", "stress"] {
  for portrait in [false, true] {
    let (ya, ca, w, h) = readPlanes(outputs2["\(lname)\(portrait)A"]!)
    for v in ["CP", "CL"] {
      let (yv, cv, _, _) = readPlanes(outputs2["\(lname)\(portrait)\(v)"]!)
      var se = 0.0
      var maxd = 0.0
      var sec = 0.0
      for i in 0..<(w * h) {
        let d = Double(yv[i]) - (16 + Double(ya[i]) * 219 / 255)
        se += d * d
        maxd = max(maxd, abs(d))
      }
      for i in 0..<(w * h / 2) {
        let d = Double(cv[i]) - (128 + (Double(ca[i]) - 128) * 224 / 255)
        sec += d * d
      }
      print(
        String(
          format: "fidelity %@ %@ %@ vs A: luma RMSE %.2f max %.0f chroma RMSE %.2f", lname,
          portrait ? "P" : "L", v, (se / Double(w * h)).squareRoot(), maxd,
          (sec / Double(w * h / 2)).squareRoot()))
    }
  }
}
