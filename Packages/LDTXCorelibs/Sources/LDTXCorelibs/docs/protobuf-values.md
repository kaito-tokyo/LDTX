<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Protobuf defaults and Rational values

- Workspace codecs discard unknown and reserved fields while decoding. They do
  not preserve those fields across a read/write cycle.

- Read ordinary protobuf fields through their generated getters, which expose
  the schema's fixed defaults. Do not turn absent fields into contextual defaults
  or hide presence checks inside convenience accessors. Oneof absence must be
  handled explicitly; validation may inspect field presence.
- Construct or update Rational values through `set(num:den:)` or
  `set(decimal:)`; application code must not assign numerator or denominator
  directly. Generated protobuf code is exempt.
- Rational32 defaults to zero; Rational32DefaultOne defaults to one. Use the
  latter only for fields whose baseline is the multiplicative identity.
- `set(num:den:)` preserves the supplied representation without validation or
  reduction. `set(decimal:)` encodes a representable Decimal exactly with a
  power-of-ten denominator; an encoding overflow leaves the prior value intact.
- Read through `float`, `double`, or `decimal`. Zero denominators follow the
  numeric type's division rules, including NaN for `0/0`; do not reinterpret
  that representation as zero.
- Transform translation defaults to zero and scale defaults to one through
  their protobuf types. Scale has no sign restriction.
- Transform translation is a coordinate normalized by the canvas, not a value
  limited to [0, 1]. Validation and rendering must not clamp it; the compositor
  clips layers that extend past the canvas. Insets are fractions of the content
  and remain limited to [0, 1].
- OCR minimum text height uses its protobuf default of zero. Absence does not
  select Vision's framework default.
- Decimal editing uses `decimal` and `set(decimal:)`. Float and Double have no
  generic setters; each caller owns its quantization and encoding policy.

- Continuous sliders use an explicit encoding precision instead of parsing the
  full decimal expansion of a Double. Gradient sliders use a denominator of
  1,000,000. Unrepresentable input preserves the last value rather than
  replacing it with an empty Rational.
- Every decibel-valued Rational32 uses a fixed denominator of 10, including
  channel gains, master volumes, and monitor volumes. The numerator represents
  tenths of a decibel. Quantize committed values to 0.1 dB and do not reduce the
  fraction: zero is stored as `0/10`, and -11.9 dB as `-119/10`.
- Reject non-finite or unrepresentable decibel edits before changing the model,
  preserving the previous value and the invalid editing draft.
