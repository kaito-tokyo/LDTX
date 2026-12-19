// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs

/// The document information needed by Workspace UI, independent of its persistence API.
@MainActor
public protocol WorkspaceDocumentContext: AnyObject {
  var fileURL: URL? { get }
  /// Last content read from the canonical package.
  var workspaceSnapshot: WorkspaceV4Bundle? { get }
  var lastContentModificationDate: Date? { get }
}

extension WorkspaceDocumentContext {
  public var workspaceSnapshot: WorkspaceV4Bundle? { nil }
  public var lastContentModificationDate: Date? { nil }
}
