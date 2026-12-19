// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia

/// Carries a ready `CMSampleBuffer` across a concurrency boundary to the stages that read it.
///
/// This is the one `@unchecked Sendable` wrapper allowed for sample buffers; see the media
/// ownership rule in `docs/class-model.md`.
// @unchecked Sendable: LDTX never changes a ready sample buffer's data, timing or attachments, and
// every stage that receives one through a handoff only reads it.
public struct SampleBufferHandoff: @unchecked Sendable {
  public let value: CMSampleBuffer

  public init(value: CMSampleBuffer) {
    self.value = value
  }
}
