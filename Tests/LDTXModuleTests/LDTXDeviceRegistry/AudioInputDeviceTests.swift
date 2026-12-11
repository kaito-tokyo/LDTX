// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

@testable import LDTXDeviceRegistry
import Testing

@Suite(.tags(.easy))
struct AudioInputDeviceUnitTestSuite {
  @Test("LUB-1009: Only devices with input channels and identifiers are listed")
  func onlyDevicesWithInputChannelsAndIdentifiersAreListed() {
    let device = CoreAudioInputDeviceEnumerator.makeInputDevice(
      uid: "core-audio-uid",
      name: "USB Microphone",
      inputChannelCount: 2
    )
    expectEqual(
      device, AudioInputDevice(uid: "core-audio-uid", name: "USB Microphone", inputChannelCount: 2))
    expectEqual(device?.id, "core-audio-uid")
    expectTrue(
      CoreAudioInputDeviceEnumerator.makeInputDevice(
        uid: "core-audio-uid", name: "Output Only", inputChannelCount: 0) == nil)
    expectTrue(
      CoreAudioInputDeviceEnumerator.makeInputDevice(
        uid: "", name: "Unnamed Device", inputChannelCount: 1) == nil)
  }
}
