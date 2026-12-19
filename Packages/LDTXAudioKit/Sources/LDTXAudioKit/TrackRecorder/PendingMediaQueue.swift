// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

/// A first-in, first-out queue for the media a segmented writer has not appended yet.
///
/// Removing from the front only advances an index; the consumed prefix is dropped once it is
/// at least half the storage, so draining a queue of `n` elements costs `O(n)` instead of the
/// `O(n²)` of repeated `Array.removeFirst()`.
public struct PendingMediaQueue<Element> {
  private var storage: [Element] = []
  private var head = 0

  public init() {}

  public var isEmpty: Bool { head == storage.count }
  public var count: Int { storage.count - head }
  public var first: Element? { isEmpty ? nil : storage[head] }
  public var last: Element? { isEmpty ? nil : storage[storage.count - 1] }

  public mutating func append(_ element: Element) {
    storage.append(element)
  }

  public mutating func append<S: Sequence>(contentsOf elements: S) where S.Element == Element {
    storage.append(contentsOf: elements)
  }

  /// Replaces the front element. The queue must not be empty.
  public mutating func replaceFirst(with element: Element) {
    precondition(!isEmpty)
    storage[head] = element
  }

  /// Removes and returns the front element. The queue must not be empty.
  @discardableResult
  public mutating func removeFirst() -> Element {
    precondition(!isEmpty)
    let element = storage[head]
    head += 1
    if head == storage.count {
      storage.removeAll(keepingCapacity: true)
      head = 0
    } else if head >= 1_024, head * 2 >= storage.count {
      storage.removeFirst(head)
      head = 0
    }
    return element
  }

  public mutating func removeAll() {
    storage.removeAll()
    head = 0
  }

  /// Sorts the elements still in the queue.
  public mutating func sort(by areInIncreasingOrder: (Element, Element) throws -> Bool) rethrows {
    if head > 0 {
      storage.removeFirst(head)
      head = 0
    }
    try storage.sort(by: areInIncreasingOrder)
  }
}
