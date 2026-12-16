// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// The hardware and OS summary Twitch's GetClientConfiguration uses to choose tracks.
///
/// It follows what OBS Studio reports on Apple silicon: the CPU brand string stands in for the
/// GPU model, with Apple's PCI vendor ID.
public struct TwitchSystemInformation: Equatable, Sendable {
  public var cpuName: String
  public var physicalCores: Int
  public var logicalCores: Int
  public var totalMemory: Int
  public var freeMemory: Int
  /// `NSProcessInfo.operatingSystemVersionString`, e.g. "Version 27.2 (Build 27C52)".
  public var operatingSystemVersion: String
  public var isARM: Bool

  public init(
    cpuName: String, physicalCores: Int, logicalCores: Int, totalMemory: Int, freeMemory: Int,
    operatingSystemVersion: String, isARM: Bool
  ) {
    self.cpuName = cpuName
    self.physicalCores = physicalCores
    self.logicalCores = logicalCores
    self.totalMemory = totalMemory
    self.freeMemory = freeMemory
    self.operatingSystemVersion = operatingSystemVersion
    self.isARM = isARM
  }

  /// The running Mac's information.
  public static func current() -> TwitchSystemInformation {
    let processInfo = ProcessInfo.processInfo
    #if arch(arm64)
      let isARM = true
    #else
      let isARM = false
    #endif
    return TwitchSystemInformation(
      cpuName: sysctlString("machdep.cpu.brand_string") ?? "Unknown",
      physicalCores: sysctlInteger("hw.physicalcpu") ?? processInfo.processorCount,
      logicalCores: sysctlInteger("hw.logicalcpu") ?? processInfo.processorCount,
      totalMemory: Int(clamping: processInfo.physicalMemory),
      freeMemory: availableMemory(),
      operatingSystemVersion: processInfo.operatingSystemVersionString,
      isARM: isARM)
  }

  private static func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
    let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
  }

  private static func sysctlInteger(_ name: String) -> Int? {
    var value: Int64 = 0
    var size = MemoryLayout<Int64>.size
    guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
    return Int(value)
  }

  /// Free plus inactive pages, which macOS can hand to a process without swapping.
  private static func availableMemory() -> Int {
    var statistics = vm_statistics64()
    var count = mach_msg_type_number_t(
      MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &statistics) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
      }
    }
    guard result == KERN_SUCCESS else { return 0 }
    let pageSize = sysctlInteger("hw.pagesize") ?? 16_384
    return Int(statistics.free_count + statistics.inactive_count) * pageSize
  }
}
