// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Metal

/// A framework's compiled Metal library could not be loaded.
public struct MetalBundleLibraryError: LocalizedError, Equatable {
  public let bundle: String
  public let cause: String

  public var errorDescription: String? {
    "The Metal shaders of \(bundle) could not be loaded: \(cause)"
  }
}

/// Loads the shaders that Xcode compiled into a framework's `default.metallib`.
///
/// There is no fallback to compiling `.metal` sources at run time or to another bundle's library:
/// a missing or unreadable library is a packaging error, reported here by bundle name and cause
/// instead of later as a function that cannot be found.
public enum MetalBundleLibrary {
  public static func make(device: MTLDevice, bundleOf token: AnyClass) throws -> MTLLibrary {
    let bundle = Bundle(for: token)
    do {
      return try device.makeDefaultLibrary(bundle: bundle)
    } catch {
      throw MetalBundleLibraryError(
        bundle: bundle.bundleURL.lastPathComponent, cause: error.localizedDescription)
    }
  }
}
