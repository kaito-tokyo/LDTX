// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia

/// How much media a recording writer may hold while its `AVAssetWriter` input is not ready.
/// Past either bound the writer fails instead of growing without limit; every segmented writer
/// uses these figures. `InputDeviceSegmentedMP4Writer` in LDTXAudioKit, which cannot import
/// this module, repeats them.
public enum SegmentedMP4PendingMediaLimit {
  public static let maximumDuration = CMTime(seconds: 30, preferredTimescale: 600)
  public static let maximumCount = 10_000

  public static func isExceeded(
    count: Int, earliestPresentationTime: CMTime, latestPresentationTime: CMTime
  ) -> Bool {
    guard count <= maximumCount else { return true }
    guard earliestPresentationTime.isNumeric, latestPresentationTime.isNumeric else { return false }
    return latestPresentationTime - earliestPresentationTime > maximumDuration
  }
}
