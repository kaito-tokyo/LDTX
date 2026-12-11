// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Testing
import nanopb

// SwiftPM does not pass a target's C defines to its dependents, so the Swift
// Clang importer sees nanopb's configuration only through the defaults in the
// vendored pb.h. Without them, Swift would lay out nanopb's structs
// differently from the C runtime and generated code, without any diagnostic.
@Suite
struct NanopbConfigurationUnitTestSuite {
  @Test("Swift sees the same configuration macros as the nanopb runtime")
  func configurationMacros() {
    expectEqual(PB_FIELD_32BIT, 1)
    expectEqual(PB_NO_PACKED_STRUCTS, 1)
    expectEqual(PB_ENABLE_MALLOC, 1)
  }

  @Test("Swift lays out nanopb's structs as the 32-bit field configuration")
  func structLayout() {
    expectEqual(MemoryLayout<pb_size_t>.size, 4)
    expectEqual(MemoryLayout<pb_msgdesc_t>.size, 48)
  }
}
