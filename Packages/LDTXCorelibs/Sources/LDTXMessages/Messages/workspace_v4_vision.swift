// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

extension Ldtx_Workspace_V4_VisionRegionOfInterest {
  /// Resolves absent numerators and denominators using the input's pixel dimensions.
  /// Explicit values, including zero denominators, are preserved for validation.
  public func resolved(inputSize: (width: UInt32, height: UInt32)) throws -> Self {
    func fraction<Value: Rational32Value>(
      _ value: Value, numerator: UInt32, denominator: UInt32
    ) throws -> Value {
      var result = value
      guard let num = value.num ?? Int32(exactly: numerator) else {
        throw Rational32EncodingError.unrepresentableDecimal
      }
      result.set(num: num, den: value.den ?? denominator)
      return result
    }
    var result = self
    result.x = try fraction(x ?? .init(), numerator: 0, denominator: inputSize.width)
    result.y = try fraction(y ?? .init(), numerator: 0, denominator: inputSize.height)
    result.width = try fraction(
      width ?? .init(), numerator: inputSize.width, denominator: inputSize.width)
    result.height = try fraction(
      height ?? .init(), numerator: inputSize.height, denominator: inputSize.height)
    return result
  }
}

extension Ldtx_Workspace_V4_VisionWrapper {
  public var displayName: String? {
    switch vision {
    case .ocrVision(let value): value.displayName
    case .ldtxSceneDetectorVision(let value):
      value.displayName
    case .liveTranscriptionVision(let value): value.displayName
    case nil: nil
    }
  }
  public var internalID: Int64? {
    switch vision {
    case .ocrVision(let value): value.internalID
    case .ldtxSceneDetectorVision(let value): value.internalID
    case .liveTranscriptionVision(let value): value.internalID
    case nil: nil
    }
  }
}

extension Ldtx_Workspace_V4_LiveTranscriptionVision {
  /// The number of characters published when `maximumTextLength` is unset or zero.
  public static let defaultMaximumTextLength: UInt32 = 60

  public var audioInputDeviceInternalIDIfPresent: Int64? {
    get {
      guard let audioInputDeviceInternalID, audioInputDeviceInternalID != 0 else { return nil }
      return audioInputDeviceInternalID
    }
    set {
      if let newValue, newValue != 0 {
        audioInputDeviceInternalID = newValue
      } else {
        audioInputDeviceInternalID = nil
      }
    }
  }

  /// The model in effect; an unspecified model means the Speech Transcriber model.
  public var resolvedModel: Model {
    switch model {
    case .dictationTranscriber?: .dictationTranscriber
    default: .speechTranscriber
    }
  }

  /// The number of characters in effect; zero or unset means the default.
  public var resolvedMaximumTextLength: Int {
    Int(maximumTextLength.flatMap { $0 == 0 ? nil : $0 } ?? Self.defaultMaximumTextLength)
  }
}

extension Ldtx_Workspace_V4_OcrVision {
  public var videoComponentInternalIDIfPresent: Int64? {
    get {
      guard videoComponentInternalID != nil, videoComponentInternalID != 0 else { return nil }
      return videoComponentInternalID
    }
    set {
      if let newValue, newValue != 0 {
        videoComponentInternalID = newValue
      } else {
        videoComponentInternalID = nil
      }
    }
  }
}

extension Ldtx_Workspace_V4_LdtxSceneDetectorVision {
  public var videoComponentInternalIDIfPresent: Int64? {
    get {
      guard videoComponentInternalID != nil, videoComponentInternalID != 0 else { return nil }
      return videoComponentInternalID
    }
    set {
      if let newValue, newValue != 0 {
        videoComponentInternalID = newValue
      } else {
        videoComponentInternalID = nil
      }
    }
  }
}
