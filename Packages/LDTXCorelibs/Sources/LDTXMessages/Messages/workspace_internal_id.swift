// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

/// The bit layout of an LdtxInternalId: `(milliseconds << 15) | (sub << 1) | 1`.
///
/// The millisecond part identifies an entity. Sub number 1 is the entity itself;
/// higher sub numbers are defined by the component that owns the entity, and sub
/// number 0 is reserved.
public enum LdtxInternalID {
  public static let entitySub: Int64 = 1
  public static let maximumSub: Int64 = 0x3fff
  public static let maximumMilliseconds: Int64 = 0x0000_FFFF_FFFF_FFFF

  /// The ID with `sub` under the millisecond part `milliseconds`.
  public static func make(milliseconds: Int64, sub: Int64 = entitySub) -> Int64 {
    ((milliseconds & maximumMilliseconds) << 15) | ((sub & maximumSub) << 1) | 1
  }

  /// The millisecond part of `id`, which two different entities never share.
  public static func milliseconds(of id: Int64) -> Int64 { id >> 15 }

  /// The sub number of `id`.
  public static func sub(of id: Int64) -> Int64 { (id >> 1) & maximumSub }

  /// The entity ID sharing the millisecond part of `id`.
  public static func entityID(of id: Int64) -> Int64 {
    make(milliseconds: milliseconds(of: id))
  }

  /// Whether `id` is a positive ID in the format whose sub number is 1.
  public static func isEntityID(_ id: Int64) -> Bool { id > 0 && entityID(of: id) == id }
}
