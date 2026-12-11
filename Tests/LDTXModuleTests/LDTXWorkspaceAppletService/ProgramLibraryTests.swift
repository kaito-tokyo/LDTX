// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
@testable import LDTXWorkspaceAppletService
import Testing

@Suite(.tags(.easy))
struct ProgramLibraryUnitTestSuite {
  @Test("LUB-1065: Appended program starts with both required silent mixes")
  func appendedProgramStartsWithBothRequiredSilentMixes() throws {
    let service = InMemoryProgramLibraryService()
    var library = ProgramLibrary(service: service)

    let record = try library.appendEmpty(named: "Program")

    expectEqual(record.landscape.composite.audioChannels.map(\.component), [.silentAudio])
    expectEqual(record.portrait.composite.audioChannels.map(\.component), [.silentAudio])
  }

  @Test("LUB-1065: Move changes only the program order") func moveChangesOnlyTheProgramOrder()
    throws
  {
    var library = ProgramLibrary(service: InMemoryProgramLibraryService())
    _ = try library.appendEmpty(named: "One")
    _ = try library.appendEmpty(named: "Two")
    _ = try library.appendEmpty(named: "Three")

    try expectTrue(library.move(named: "Two", by: 1))

    expectEqual(library.records.map(\.name), ["One", "Three", "Two"])
    expectEqual(library.selectedRecordName, "Three")
  }

  @Test("LUB-1065: Move at boundary does not persist an invalid order")
  func moveAtBoundaryDoesNotPersistAnInvalidOrder() throws {
    var library = ProgramLibrary(service: InMemoryProgramLibraryService())
    _ = try library.appendEmpty(named: "One")
    _ = try library.appendEmpty(named: "Two")

    try expectTrue(!library.move(named: "One", by: -1))
    try expectTrue(!library.move(named: "Two", by: 1))
    expectEqual(library.records.map(\.name), ["One", "Two"])
  }
}
