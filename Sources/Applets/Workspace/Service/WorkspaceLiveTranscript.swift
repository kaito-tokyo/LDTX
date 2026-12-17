// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

/// The recent speech of one Live Transcription Vision, as published to its text variable.
///
/// Speech-to-text modules deliver two kinds of results. A finalized result never changes.
/// A volatile result is a tentative transcription of the audio after the last finalized
/// result; each one replaces the previous volatile result. The published text is the
/// finalized text followed by the latest volatile text, so words appear as soon as they
/// are recognized and are corrected in place when they are finalized.
public struct WorkspaceLiveTranscript: Equatable, Sendable {
  public let maximumLength: Int
  public private(set) var finalized = ""
  public private(set) var volatile = ""

  public init(maximumLength: Int) {
    self.maximumLength = max(1, maximumLength)
  }

  /// Appends a finalized result and discards the volatile result it replaces.
  public mutating func finalize(_ text: String) {
    finalized += text
    volatile = ""
    // Only the end of the finalized text can be published. Keep some extra
    // characters so that spacing is normalized with its real neighbors.
    let retained = maximumLength + 16
    if finalized.count > retained * 2 {
      finalized = String(finalized.suffix(retained))
    }
  }

  /// Replaces the volatile result.
  public mutating func update(volatile text: String) {
    volatile = text
  }

  /// The text published to the variable: the most recent characters, at most `maximumLength`.
  public var text: String {
    let normalized = Self.normalizedSpacing(finalized + volatile)
    guard normalized.count > maximumLength else { return normalized }
    var tail = Substring(normalized.suffix(maximumLength))
    // A truncated line should not start with the separator of the dropped clause.
    while let first = tail.first, Self.leadingSeparators.contains(first) {
      tail = tail.dropFirst()
    }
    return String(tail)
  }

  private static let leadingSeparators: Set<Character> = [
    " ", "、", "。", "，", "．", ",", ".", "？", "！", "?", "!",
  ]

  /// Removes the spaces that speech models insert next to non-ASCII text.
  ///
  /// Models such as SpeechTranscriber separate an English word or a number from the
  /// surrounding Japanese with a space ("配信は LDTXで"), and put a space before
  /// a full-width question mark. Spaces between two ASCII characters, as between
  /// English words, are kept.
  public static func normalizedSpacing(_ text: String) -> String {
    let characters = Array(text)
    var result = ""
    result.reserveCapacity(text.utf8.count)
    for (index, character) in characters.enumerated() {
      if character == " " || character == "\u{3000}" {
        let previous = index > 0 ? characters[index - 1] : nil
        let next = index + 1 < characters.count ? characters[index + 1] : nil
        guard let previous, let next, previous.isASCII, next.isASCII, previous != " ",
          next != " "
        else { continue }
      }
      result.append(character)
    }
    return result.trimmingSpaces()
  }
}

extension String {
  fileprivate func trimmingSpaces() -> String {
    var characters = Substring(self)
    while characters.first == " " { characters = characters.dropFirst() }
    while characters.last == " " { characters = characters.dropLast() }
    return String(characters)
  }
}

/// Detects the end of speech at which a Live Transcription Vision finalizes its results.
///
/// Speech-to-text modules finalize on their own schedule, which can be many seconds
/// after a sentence ends. Requesting finalization when speech ends publishes each
/// sentence's corrected text soon after it is spoken.
///
/// The detector reads the speech confidence of overlapping sound classification
/// windows. Unlike a level threshold, it tells speech from steady microphone noise
/// and from game sound that reaches the microphone.
public struct WorkspaceSpeechPauseDetector: Equatable, Sendable {
  /// The duration of each classification window, in seconds.
  public static let windowDuration: Double = 0.5
  /// The fraction by which consecutive windows overlap; windows start every 0.1 seconds.
  public static let overlapFactor: Double = 0.8
  /// The speech confidence at or above which a window counts as speech.
  public static let speechConfidence: Double = 0.5

  private var hasSpeech = false

  public init() {}

  /// Accounts for one classification window and returns whether finalization should be
  /// requested: the first window without speech after a window with speech.
  public mutating func consume(speechConfidence confidence: Double) -> Bool {
    if confidence >= Self.speechConfidence {
      hasSpeech = true
      return false
    }
    guard hasSpeech else { return false }
    hasSpeech = false
    return true
  }
}
