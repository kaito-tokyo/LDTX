// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Metal
import QuartzCore

/// Match the arithmetic and logical traffic of the two isolated Release stress tests.
actor Pressure {
  private let queue: MTLCommandQueue
  private let arithmetic: MTLComputePipelineState
  private let transfer: MTLComputePipelineState
  private let source: MTLBuffer
  private let destination: MTLBuffer

  enum Failure: Error {
    case unavailable, interrupted, overheated
  }

  init() throws {
    let bytes = 96 * 1024 * 1024
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
      let source = device.makeBuffer(length: bytes, options: .storageModeShared),
      let destination = device.makeBuffer(length: bytes, options: .storageModeShared)
    else { throw Failure.unavailable }
    self.source = source
    self.destination = destination
    self.queue = queue
    let values = source.contents().bindMemory(to: Float.self, capacity: bytes / 4)
    var seed: UInt32 = 31
    for i in 0..<(bytes / 4) {
      seed = seed &* 1_664_525 &+ 1_013_904_223
      values[i] = Float(seed) / Float(UInt32.max)
    }
    let library = try device.makeLibrary(
      source: """
        #include <metal_stdlib>
        using namespace metal;
        kernel void arithmetic(device const float4 *src [[buffer(0)]],
                               device float4 *dst [[buffer(1)]],
                               uint i [[thread_position_in_grid]]) {
          float4 a=src[i], b=a+.1f, c=a+.2f, d=a+.3f;
          for (uint j=0; j<288; ++j) {
            a=fma(a,.9999f,.00001f); b=fma(b,.9998f,.00002f);
            c=fma(c,.9997f,.00003f); d=fma(d,.9996f,.00004f);
          }
          dst[i]=(a+b)+(c+d);
        }
        kernel void transfer(device const uint4 *src [[buffer(0)]],
                             device uint4 *dst [[buffer(1)]],
                             uint i [[thread_position_in_grid]]) {
          dst[i]=src[i];
        }
        """, options: nil)
    guard let compute = library.makeFunction(name: "arithmetic"),
      let move = library.makeFunction(name: "transfer")
    else { throw Failure.unavailable }
    arithmetic = try device.makeComputePipelineState(function: compute)
    transfer = try device.makeComputePipelineState(function: move)
  }

  private func submit(copy: Bool) throws {
    guard let command = queue.makeCommandBuffer(),
      let encoder = command.makeComputeCommandEncoder()
    else { throw Failure.unavailable }
    encoder.setComputePipelineState(copy ? transfer : arithmetic)
    encoder.setBuffer(source, offset: 0, index: 0)
    encoder.setBuffer(destination, offset: 0, index: 1)
    let count = copy ? source.length / 16 : 262_144
    encoder.dispatchThreads(
      MTLSize(width: count, height: 1, depth: 1),
      threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    encoder.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    guard command.status == .completed else { throw Failure.interrupted }
  }

  func run(start: Double, seconds: Int) async throws {
    for _ in 0..<8 {
      try submit(copy: false)
      try submit(copy: true)
    }
    let order = Array("IGMIGMIMGIMG")
    for interval in stride(from: 0, to: seconds, by: 30) {
      let begin = start + 120 + Double(interval)
      let end = min(start + 120 + Double(seconds), begin + 30)
      let wait = begin - CACurrentMediaTime()
      if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
      let mode = order[(interval / 30) % order.count]
      var commands = 0
      if mode != "I" {
        while CACurrentMediaTime() < end {
          if commands.isMultiple(of: 100), ProcessInfo.processInfo.thermalState.rawValue >= 2 {
            throw Failure.overheated
          }
          try autoreleasepool { try self.submit(copy: mode == "M") }
          commands += 1
        }
      }
      print("load,+\(interval + 120),\(mode),\(commands)")
      fflush(stdout)
    }
  }
}
