// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXAppHelper
import LDTXUtils

@main
struct LDTXHelperCommand {
  static func main() async {
    await LdtxCLI.main(additionalCommands: [
      .init(name: "app") { try EmptyAppAutomationService().execute(operation: "app") },
      .init(name: "mcp") { try await AppAutomationMCPServer().run() },
    ])
  }
}
