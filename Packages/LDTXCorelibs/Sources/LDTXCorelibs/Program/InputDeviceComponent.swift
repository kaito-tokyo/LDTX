// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#if os(Linux)
  import FoundationEssentials
  internal import Glibc
#else
  import Foundation
#endif

/// The placement of an input video component on the Program canvas.
///
/// This is deliberately distinct from the input processing parameters.  A
/// Destination is consumed directly by the compositor command encoder, while
/// crop and background removal describe the input pipeline that produces the
/// source texture.
public struct InputDeviceDestination: Codable, Equatable, Sendable {
  public var x: Float
  public var y: Float
  public var scaleX: Float
  public var scaleY: Float

  public init(x: Float = 0, y: Float = 0, scale: Float = 1) {
    self.x = x
    self.y = y
    scaleX = scale
    scaleY = scale
  }

  public init(x: Float = 0, y: Float = 0, scaleX: Float, scaleY: Float) {
    self.x = x
    self.y = y
    self.scaleX = scaleX
    self.scaleY = scaleY
  }

  public var scale: Float {
    get { scaleX }
    set {
      scaleX = newValue
      scaleY = newValue
    }
  }

  enum CodingKeys: String, CodingKey {
    case x
    case y
    case scale
    case scaleX
    case scaleY
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    x = try container.decodeIfPresent(Float.self, forKey: .x) ?? 0
    y = try container.decodeIfPresent(Float.self, forKey: .y) ?? 0
    let legacyScale = try container.decodeIfPresent(Float.self, forKey: .scale) ?? 1
    scaleX = try container.decodeIfPresent(Float.self, forKey: .scaleX) ?? legacyScale
    scaleY = try container.decodeIfPresent(Float.self, forKey: .scaleY) ?? legacyScale
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(x, forKey: .x)
    try container.encode(y, forKey: .y)
    try container.encode(scaleX, forKey: .scaleX)
    try container.encode(scaleY, forKey: .scaleY)
  }
}

public struct InputDeviceComponent: ProgramComponentParameters {
  public var inputDeviceID: String?
  public var sourceCropTop: Float
  public var sourceCropRight: Float
  public var sourceCropBottom: Float
  public var sourceCropLeft: Float
  public var destinationX: Float
  public var destinationY: Float
  public var destinationScaleX: Float
  public var destinationScaleY: Float
  public var removesBackground: Bool

  enum CodingKeys: String, CodingKey {
    case inputDeviceID
    case sourceCropTop
    case sourceCropRight
    case sourceCropBottom
    case sourceCropLeft
    case destinationX
    case destinationY
    case destinationScale
    case destinationScaleX
    case destinationScaleY
    case removesBackground
  }

  public init(
    inputDeviceID: String? = nil,
    sourceCropTop: Float = 0,
    sourceCropRight: Float = 0,
    sourceCropBottom: Float = 0,
    sourceCropLeft: Float = 0,
    destinationX: Float = 0,
    destinationY: Float = 0,
    destinationScale: Float = 1,
    removesBackground: Bool = false
  ) {
    self.inputDeviceID = inputDeviceID
    self.sourceCropTop = sourceCropTop
    self.sourceCropRight = sourceCropRight
    self.sourceCropBottom = sourceCropBottom
    self.sourceCropLeft = sourceCropLeft
    self.destinationX = destinationX
    self.destinationY = destinationY
    self.destinationScaleX = destinationScale
    self.destinationScaleY = destinationScale
    self.removesBackground = removesBackground
  }

  public init(
    inputDeviceID: String? = nil,
    sourceCropTop: Float = 0,
    sourceCropRight: Float = 0,
    sourceCropBottom: Float = 0,
    sourceCropLeft: Float = 0,
    destinationX: Float = 0,
    destinationY: Float = 0,
    destinationScaleX: Float,
    destinationScaleY: Float,
    removesBackground: Bool = false
  ) {
    self.inputDeviceID = inputDeviceID
    self.sourceCropTop = sourceCropTop
    self.sourceCropRight = sourceCropRight
    self.sourceCropBottom = sourceCropBottom
    self.sourceCropLeft = sourceCropLeft
    self.destinationX = destinationX
    self.destinationY = destinationY
    self.destinationScaleX = destinationScaleX
    self.destinationScaleY = destinationScaleY
    self.removesBackground = removesBackground
  }

  public var destination: InputDeviceDestination {
    get {
      InputDeviceDestination(
        x: destinationX,
        y: destinationY,
        scaleX: destinationScaleX,
        scaleY: destinationScaleY
      )
    }
    set {
      destinationX = newValue.x
      destinationY = newValue.y
      destinationScaleX = newValue.scaleX
      destinationScaleY = newValue.scaleY
    }
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    inputDeviceID = try container.decodeIfPresent(String.self, forKey: .inputDeviceID)
    sourceCropTop = try container.decodeIfPresent(Float.self, forKey: .sourceCropTop) ?? 0
    sourceCropRight = try container.decodeIfPresent(Float.self, forKey: .sourceCropRight) ?? 0
    sourceCropBottom = try container.decodeIfPresent(Float.self, forKey: .sourceCropBottom) ?? 0
    sourceCropLeft = try container.decodeIfPresent(Float.self, forKey: .sourceCropLeft) ?? 0
    destinationX = try container.decodeIfPresent(Float.self, forKey: .destinationX) ?? 0
    destinationY = try container.decodeIfPresent(Float.self, forKey: .destinationY) ?? 0
    let legacyScale = try container.decodeIfPresent(Float.self, forKey: .destinationScale) ?? 1
    destinationScaleX =
      try container.decodeIfPresent(Float.self, forKey: .destinationScaleX) ?? legacyScale
    destinationScaleY =
      try container.decodeIfPresent(Float.self, forKey: .destinationScaleY) ?? legacyScale
    removesBackground =
      try container.decodeIfPresent(Bool.self, forKey: .removesBackground) ?? false
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encodeIfPresent(inputDeviceID, forKey: .inputDeviceID)
    try container.encode(sourceCropTop, forKey: .sourceCropTop)
    try container.encode(sourceCropRight, forKey: .sourceCropRight)
    try container.encode(sourceCropBottom, forKey: .sourceCropBottom)
    try container.encode(sourceCropLeft, forKey: .sourceCropLeft)
    try container.encode(destinationX, forKey: .destinationX)
    try container.encode(destinationY, forKey: .destinationY)
    try container.encode(destinationScaleX, forKey: .destinationScaleX)
    try container.encode(destinationScaleY, forKey: .destinationScaleY)
    try container.encode(removesBackground, forKey: .removesBackground)
  }

  public var destinationScale: Float {
    get { destinationScaleX }
    set {
      destinationScaleX = newValue
      destinationScaleY = newValue
    }
  }
}
