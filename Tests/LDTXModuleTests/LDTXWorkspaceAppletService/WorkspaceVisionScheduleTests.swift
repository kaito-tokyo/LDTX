// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
@testable import LDTXWorkspaceAppletService
import Testing

@Suite("Vision schedule planning", .tags(.easy))
struct WorkspaceVisionScheduleUnitTestSuite {
  @Test("LUB-1029: Output retains membership but allows ordering and mix changes")
  func outputRetainsMembershipButAllowsOrderingAndMixChanges() {
    var live = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    live.landscapeProgramPreferences[1, default: .init()].videoLayerInternalIds = [3, 5, 5]
    let baseline = live
    live.landscapeProgramPreferences[1, default: .init()].videoLayerInternalIds = [5, 3, 5]
    expectEqual(
      WorkspaceV4PersistenceCoordinator.preferencesDuringOutput(live, membership: baseline), live)
    live.landscapeProgramPreferences[1, default: .init()].videoLayerInternalIds = [3, 7]
    live.landscapeProgramPreferences[1, default: .init()].audioMasterVolumeDecibels = .with {
      $0.set(num: -100, den: 10)
    }
    live.landscapeProgramPreferences[1, default: .init()].videoLayerHidden[3] = true
    let safe = WorkspaceV4PersistenceCoordinator.preferencesDuringOutput(live, membership: baseline)
    expectEqual(safe.landscapeProgramPreferences[1]?.videoLayerInternalIds, [3, 5, 5])
    expectEqual(safe.landscapeProgramPreferences[1]?.audioMasterVolumeDecibels?.num, -100)
    expectEqual(safe.landscapeProgramPreferences[1]?.videoLayerHidden[3], true)
  }

  @MainActor
  @Test("LUB-1029: Repeated reloads retain missing layers without freezing the other layers")
  func reloadRetainsLastPresentation() throws {
    var live = WorkspaceV4Bundle(definition: .init(), preferences: .init())
    live.preferences.landscapeProgramPreferences[1] = .with {
      $0.videoLayerInternalIds = [3, 5, 5]
      $0.videoLayerHidden[3] = true
      $0.videoLayerHidden[5] = true
    }
    let coordinator = WorkspaceV4PersistenceCoordinator(
      workspaceSnapshot: { live }, replaceWorkspace: { live = $0 })
    try coordinator.adoptRuntimeWorkspace(live)
    coordinator.setOutputActive(true)
    let crop = Ldtx_Workspace_V4_BasicTransform.with {
      $0.rightInset = .with { $0.set(num: 1, den: 4) }
    }
    live.preferences.landscapeProgramPreferences[1]?.videoLayerInternalIds = [5, 3, 5]
    live.preferences.landscapeProgramPreferences[1]?.videoLayerTransforms[5] = crop
    coordinator.retainPresentationBeforeReload()
    // The surviving layer is deliberately reset to visible by the next reload.
    live.preferences.landscapeProgramPreferences[1] = .with { $0.videoLayerInternalIds = [3] }
    let first = try require(coordinator.runtimeWorkspace.preferences.landscapeProgramPreferences[1])
    expectEqual(first.videoLayerInternalIds, [5, 3, 5])
    expectEqual(first.videoLayerHidden, [5: true])
    expectEqual(first.videoLayerTransforms, [5: crop])
    live.preferences.landscapeProgramPreferences[1]?.videoLayerTransforms[3] = crop
    coordinator.retainPresentationBeforeReload()
    live.preferences.landscapeProgramPreferences.removeAll()
    let second = try require(
      coordinator.runtimeWorkspace.preferences.landscapeProgramPreferences[1])
    expectEqual(second.videoLayerInternalIds, [5, 3, 5])
    expectEqual(second.videoLayerHidden, [5: true])
    expectEqual(second.videoLayerTransforms, [3: crop, 5: crop])
    coordinator.setOutputActive(false)
    expectEqual(coordinator.runtimeWorkspace.preferences, live.preferences)
  }

  @MainActor
  @Test("LUB-1029: A replacement layer cannot change a retained screen on successive reloads")
  func replacementKeepsScreenPresentation() throws {
    var live = WorkspaceV4Bundle(definition: .init(), preferences: .init())
    let crop = Ldtx_Workspace_V4_BasicTransform.with {
      $0.leftInset = .with { $0.set(num: 1, den: 4) }
    }
    live.preferences.landscapeProgramPreferences[1] = .with {
      $0.videoLayerInternalIds = [3, 5]
      $0.videoLayerTransforms[3] = crop
      $0.videoLayerHidden[3] = true
      $0.videoLayerHidden[5] = true
    }
    let coordinator = WorkspaceV4PersistenceCoordinator(
      workspaceSnapshot: { live }, replaceWorkspace: { live = $0 })
    try coordinator.adoptRuntimeWorkspace(live)
    coordinator.setOutputActive(true)
    coordinator.retainPresentationBeforeReload()
    coordinator.deferredScreenRemovals = { [3] }
    live.preferences.landscapeProgramPreferences[1] = .with { $0.videoLayerInternalIds = [5, 3] }
    let first = try require(coordinator.runtimeWorkspace.preferences.landscapeProgramPreferences[1])
    expectEqual(first.videoLayerInternalIds, [3, 5])
    expectEqual(first.videoLayerHidden, [3: true])
    expectEqual(first.videoLayerTransforms, [3: crop])
    coordinator.retainPresentationBeforeReload()
    live.preferences.landscapeProgramPreferences[1]?.videoLayerTransforms[5] = crop
    let next = try require(coordinator.runtimeWorkspace.preferences.landscapeProgramPreferences[1])
    expectEqual(next.videoLayerInternalIds, [3, 5])
    expectEqual(next.videoLayerHidden, [3: true])
    expectEqual(next.videoLayerTransforms, [3: crop, 5: crop])
    coordinator.deferredScreenRemovals = { [] }
    expectEqual(coordinator.runtimeWorkspace.preferences, live.preferences)
  }

  @MainActor
  @Test("LUB-1029: Reorder live layers without crossing a retained screen on either Canvas")
  func reorderAroundRetainedScreens() throws {
    var live = WorkspaceV4Bundle(definition: .init(), preferences: .init())
    live.preferences.landscapeProgramPreferences[1] = .with {
      $0.videoLayerInternalIds = [3, 5, 7]
      $0.videoLayerHidden[3] = true
    }
    live.preferences.portraitProgramPreferences[1] = .with {
      $0.videoLayerInternalIds = [5, 7, 3, 5, 8, 9, 6, 10, 11]
    }
    let coordinator = WorkspaceV4PersistenceCoordinator(
      workspaceSnapshot: { live }, replaceWorkspace: { live = $0 })
    try coordinator.adoptRuntimeWorkspace(live)
    coordinator.setOutputActive(true)
    coordinator.retainPresentationBeforeReload()
    coordinator.deferredScreenRemovals = { [3, 6] }
    // The replacement uses the same ID on Landscape. Portrait omits the second screen.
    live.preferences.landscapeProgramPreferences[1] = .with {
      $0.videoLayerInternalIds = [3, 7, 5]
    }
    live.preferences.portraitProgramPreferences[1]?.videoLayerInternalIds = [
      7, 5, 3, 9, 8, 5, 10, 11,
    ]
    let first = coordinator.runtimeWorkspace.preferences
    expectEqual(first.landscapeProgramPreferences[1]?.videoLayerInternalIds, [3, 7, 5])
    expectEqual(first.landscapeProgramPreferences[1]?.videoLayerHidden, [3: true])
    expectEqual(
      first.portraitProgramPreferences[1]?.videoLayerInternalIds, [7, 5, 3, 9, 8, 5, 6, 10, 11])

    coordinator.retainPresentationBeforeReload()
    // Swapping the layers on either side of a screen would uncover the input
    // even if its index did not change. The final pair can still swap.
    live.preferences.portraitProgramPreferences[1]?.videoLayerInternalIds = [
      9, 5, 3, 7, 8, 5, 6, 11, 10,
    ]
    live.preferences.landscapeProgramPreferences.removeAll()
    let second = coordinator.runtimeWorkspace.preferences
    expectEqual(second.landscapeProgramPreferences, first.landscapeProgramPreferences)
    expectEqual(
      second.portraitProgramPreferences[1]?.videoLayerInternalIds, [7, 5, 3, 9, 8, 5, 6, 11, 10])
    coordinator.deferredScreenRemovals = { [] }
    coordinator.setOutputActive(false)
    expectEqual(coordinator.runtimeWorkspace.preferences, live.preferences)
  }

  @MainActor
  @Test("LUB-1029: A replacement screen ID cannot block edits in an intact group")
  func reorderAfterScreenIDReuse() throws {
    var live = WorkspaceV4Bundle(definition: .init(), preferences: .init())
    live.preferences.landscapeProgramPreferences[1, default: .init()].videoLayerInternalIds =
      [1, 2, 3, 4, 5]
    live.preferences.portraitProgramPreferences = live.preferences.landscapeProgramPreferences
    let coordinator = WorkspaceV4PersistenceCoordinator(
      workspaceSnapshot: { live }, replaceWorkspace: { live = $0 })
    try coordinator.adoptRuntimeWorkspace(live)
    coordinator.setOutputActive(true)
    coordinator.retainPresentationBeforeReload()
    coordinator.deferredScreenRemovals = { [3] }

    // A reload moves the replacement to opposite ends of the two stacks
    // and removes one layer from the group on the other side.
    live.preferences.landscapeProgramPreferences[1]?.videoLayerInternalIds = [3, 1, 2, 4]
    live.preferences.portraitProgramPreferences[1]?.videoLayerInternalIds = [2, 4, 5, 3]
    let reloaded = coordinator.runtimeWorkspace.preferences
    expectEqual(reloaded.landscapeProgramPreferences[1]?.videoLayerInternalIds, [1, 2, 3, 4, 5])
    expectEqual(reloaded.portraitProgramPreferences[1]?.videoLayerInternalIds, [1, 2, 3, 4, 5])

    live.preferences.landscapeProgramPreferences[1]?.videoLayerInternalIds = [3, 2, 1, 4]
    live.preferences.portraitProgramPreferences[1]?.videoLayerInternalIds = [2, 5, 4, 3]
    let edited = coordinator.runtimeWorkspace.preferences
    expectEqual(edited.landscapeProgramPreferences[1]?.videoLayerInternalIds, [2, 1, 3, 4, 5])
    expectEqual(edited.portraitProgramPreferences[1]?.videoLayerInternalIds, [1, 2, 3, 5, 4])
  }

  @MainActor
  @Test(
    "LUB-1029: A move across a retained screen preserves the latest accepted order",
    arguments: [false, true])
  func retainAcceptedOrderAfterCrossing(reuseID: Bool) throws {
    var live = WorkspaceV4Bundle(definition: .init(), preferences: .init())
    live.preferences.landscapeProgramPreferences[1] = .with {
      $0.videoLayerInternalIds = [2, 3, 5, 7]
    }
    live.preferences.portraitProgramPreferences[1] = .with {
      $0.videoLayerInternalIds = [5, 7, 3, 2]
    }
    let coordinator = WorkspaceV4PersistenceCoordinator(
      workspaceSnapshot: { live }, replaceWorkspace: { live = $0 })
    try coordinator.adoptRuntimeWorkspace(live)
    coordinator.setOutputActive(true)
    coordinator.retainPresentationBeforeReload()
    coordinator.deferredScreenRemovals = { [3] }
    let replacement: [Int64] = reuseID ? [3] : []
    live.preferences.landscapeProgramPreferences[1]?.videoLayerInternalIds =
      [2] + replacement + [7, 5]
    live.preferences.portraitProgramPreferences[1]?.videoLayerInternalIds =
      [7, 5] + replacement + [2]
    let accepted = coordinator.runtimeWorkspace.preferences
    expectEqual(accepted.landscapeProgramPreferences[1]?.videoLayerInternalIds, [2, 3, 7, 5])
    expectEqual(accepted.portraitProgramPreferences[1]?.videoLayerInternalIds, [7, 5, 3, 2])

    // Move layer 2 across the retained screen without another reload.
    live.preferences.landscapeProgramPreferences[1]?.videoLayerInternalIds =
      replacement + [7, 5, 2]
    live.preferences.portraitProgramPreferences[1]?.videoLayerInternalIds =
      [2, 7, 5] + replacement
    expectEqual(coordinator.runtimeWorkspace.preferences, accepted)
    coordinator.retainPresentationBeforeReload()
    live.preferences = .init()
    expectEqual(coordinator.runtimeWorkspace.preferences, accepted)
    coordinator.setOutputActive(false)
    expectEqual(coordinator.runtimeWorkspace.preferences, live.preferences)
  }

  @Test("LUB-1029: A membership change elsewhere keeps intact groups editable")
  func reorderIntactGroups() {
    func check(_ previous: [Int64], _ proposed: [Int64], _ expected: [Int64]) {
      var baseline = Ldtx_Workspace_V4_WorkspacePreferencesV4()
      baseline.landscapeProgramPreferences[1, default: .init()].videoLayerInternalIds = previous
      var live = baseline
      live.landscapeProgramPreferences[1]?.videoLayerInternalIds = proposed
      let output = WorkspaceV4PersistenceCoordinator.preferencesDuringOutput(
        live, membership: baseline, removedScreens: [3, 6])
      expectEqual(output.landscapeProgramPreferences[1]?.videoLayerInternalIds, expected)
    }
    check([1, 2, 3, 4], [2, 1], [2, 1, 3, 4])
    check([4, 3, 1, 2], [2, 1], [4, 3, 2, 1])
    check([1, 2, 3, 4, 5], [7, 2, 1, 3, 5, 4], [2, 1, 3, 5, 4])
    check([4, 4, 3, 1, 2, 6, 5, 7], [4, 2, 1, 7, 5], [4, 4, 3, 2, 1, 6, 7, 5])
    // Losing one occurrence of a shared ID only changes its own group.
    check([5, 7, 3, 5, 8, 9], [7, 5, 3, 8, 9], [7, 5, 3, 5, 8, 9])
    check([5, 7, 3, 5, 8, 9], [7, 3, 9, 8, 5], [5, 7, 3, 9, 8, 5])
    check([5, 7, 3, 5, 8, 9], [7, 5, 8, 9], [7, 5, 3, 5, 8, 9])
    check([5, 7, 3, 5, 8, 9], [7, 3, 5, 9, 8], [5, 7, 3, 5, 9, 8])
    check([5, 7, 3, 5, 8, 9], [7, 5, 3, 9, 8, 5, 5], [7, 5, 3, 5, 8, 9])
    // A new occurrence on either side need not invalidate the other
    // group, even after the separator itself disappeared from the editor.
    check([5, 7, 8, 3, 5, 9], [5, 8, 7, 9, 5, 5], [5, 8, 7, 3, 5, 9])
    check([5, 9, 3, 5, 7, 8], [5, 5, 9, 8, 5, 7], [5, 9, 3, 8, 5, 7])
    check([5, 7, 3, 5, 8, 9], [7, 5, 5, 3, 9, 8, 5], [5, 7, 3, 9, 8, 5])
    // A cross-screen swap must still be rejected when another group disappears.
    check([4, 3, 1, 2, 6, 5, 7], [7, 1, 2, 5], [4, 3, 1, 2, 6, 5, 7])
    // With no screen rows left, insert an extra copy anywhere in a
    // group. All the other groups must still adopt their live moves.
    check([1, 2, 3, 4, 5], [2, 1, 2, 5, 4], [1, 2, 3, 5, 4])
    // The middle group disambiguates which of the outer groups
    // gained or lost a copy, even when its neighbors share an ID.
    check([1, 5, 3, 2, 4, 6, 5, 7], [5, 1, 5, 4, 2, 7, 5], [1, 5, 3, 4, 2, 6, 7, 5])
    check([1, 5, 3, 2, 4, 6, 5, 7], [5, 1, 4, 2, 7, 5, 5], [5, 1, 3, 4, 2, 6, 5, 7])
    check([1, 5, 3, 2, 4, 6, 5, 7], [1, 4, 2, 7, 5], [1, 5, 3, 4, 2, 6, 7, 5])
    check([1, 5, 3, 2, 4, 6, 5, 7], [5, 1, 4, 2, 7], [5, 1, 3, 4, 2, 6, 5, 7])
    let groups: [[Int64]] = [[1, 2], [4, 5], [7, 8]]
    for index in groups.indices {
      var expected = groups.map { Array($0.reversed()) }
      expected[index] = groups[index]
      for id in groups[index] {
        for position in 0...groups[index].count {
          var live = groups.map { Array($0.reversed()) }
          live[index].insert(id, at: position)
          check(
            [1, 2, 3, 4, 5, 6, 7, 8], live.flatMap { $0 },
            expected[0] + [3] + expected[1] + [6] + expected[2])
        }
      }
    }
  }

  @MainActor
  @Test("LUB-1029: Structural reload is deferred until output is idle")
  func structuralReloadIsDeferredUntilOutputIsIdle() throws {
    var live = WorkspaceV4Bundle(definition: .init(), preferences: .init())
    live.preferences.landscapeProgramPreferences[1, default: .init()].videoLayerInternalIds = [
      3, 5,
    ]
    let coordinator = WorkspaceV4PersistenceCoordinator(
      workspaceSnapshot: { live }, replaceWorkspace: { live = $0 })
    try coordinator.adoptRuntimeWorkspace(live)
    coordinator.setOutputActive(true)
    live.preferences.landscapeProgramPreferences[1, default: .init()].videoLayerInternalIds = [
      3, 7,
    ]
    expectEqual(
      coordinator.runtimeWorkspace.preferences.landscapeProgramPreferences[1]?
        .videoLayerInternalIds, [3, 5])
    coordinator.setOutputActive(false)
    expectEqual(
      coordinator.runtimeWorkspace.preferences.landscapeProgramPreferences[1]?
        .videoLayerInternalIds, [3, 7])
  }
  @Test("LUB-1029: Distributes phases and places without overlap")
  func distributesPhasesAndPlacesWithoutOverlap() {
    var values = [0, 500_000]
    var schedule = WorkspaceVisionSchedule(
      triggers: [
        .init(visionID: 1, periodMilliseconds: 5000), .init(visionID: 2, periodMilliseconds: 5000),
      ],
      random: { _ in values.removeFirst() })
    let plan = schedule.plan(startMilliseconds: 0, random: { $0 - 1 })
    expectEqual(plan.dropped, 0)
    expectEqual(plan.entries.prefix(2).map(\.offsetMilliseconds), [0, 2500])
    expectEqual(plan.entries.count, 12)
    expectTrue(
      zip(plan.entries, plan.entries.dropFirst()).allSatisfy {
        $1.offsetMilliseconds - $0.offsetMilliseconds >= 3
      })
  }

  @Test("LUB-1029: Carries fractional and long periods across frames")
  func carriesFractionalAndLongPeriodsAcrossFrames() {
    var schedule = WorkspaceVisionSchedule(
      triggers: [.init(visionID: 1, periodMilliseconds: 70000.25)], random: { _ in 500_000 })
    expectTrue(schedule.plan(startMilliseconds: 0, random: { _ in 0 }).entries.isEmpty)
    expectEqual(
      schedule.plan(startMilliseconds: 30000, random: { _ in 0 }).entries.first?.offsetMilliseconds,
      5000)
    expectTrue(schedule.plan(startMilliseconds: 60000, random: { _ in 0 }).entries.isEmpty)
    expectEqual(
      schedule.plan(startMilliseconds: 90000, random: { _ in 0 }).entries.first?.offsetMilliseconds,
      15000)
  }

  @Test("LUB-1029: Multiple triggers for one vision remain separate")
  func multipleTriggersForOneVisionRemainSeparate() {
    var schedule = WorkspaceVisionSchedule(
      triggers: [
        .init(visionID: 1, periodMilliseconds: 15000),
        .init(visionID: 1, periodMilliseconds: 15000),
      ],
      random: { _ in 0 })
    let plan = schedule.plan(startMilliseconds: 0, random: { $0 - 1 })
    expectEqual(plan.entries.map(\.offsetMilliseconds), [0, 3, 15000, 15003])
  }

  @Test("LUB-1029: Dense input uses bounded sampling") func denseInputUsesBoundedSampling() {
    var generator = SeededGenerator(seed: 7)
    func random(_ limit: Int) -> Int { Int.random(in: 0..<limit, using: &generator) }
    var schedule = WorkspaceVisionSchedule(
      triggers: (1...100).map { .init(visionID: Int64($0), periodMilliseconds: 0.1) },
      random: random)
    let plan = schedule.plan(startMilliseconds: 0, random: random)
    expectTrue(plan.entries.count <= 10000)
    expectTrue(plan.dropped > 2_900_000)
    expectTrue(Set(plan.entries.map(\.visionID)).count > 1)
    expectTrue(plan.entries.last!.offsetMilliseconds + 3 <= 30000)
  }

  @Test("LUB-1029: Ignores invalid periods and skips missed frames")
  func ignoresInvalidPeriodsAndSkipsMissedFrames() {
    var schedule = WorkspaceVisionSchedule(
      triggers: [Double.nan, .infinity, -1, 0, 7000].map {
        .init(visionID: 1, periodMilliseconds: $0)
      },
      random: { _ in 0 })
    expectEqual(schedule.streams.count, 1)
    _ = schedule.plan(startMilliseconds: 0, random: { _ in 0 })
    let plan = schedule.plan(startMilliseconds: 90000, random: { $0 - 1 })
    expectEqual(plan.entries.first?.offsetMilliseconds, 1000)
  }

  @Test("LUB-1029: Late collisions are randomly rejected and retried")
  func lateCollisionsAreRandomlyRejectedAndRetried() {
    var schedule = WorkspaceVisionSchedule(
      triggers: (1...10).map { .init(visionID: Int64($0), periodMilliseconds: 30000) },
      random: { _ in 999_999 })
    let plan = schedule.plan(startMilliseconds: 0, random: { $0 - 1 })
    expectTrue(plan.entries.isEmpty)
    expectEqual(plan.dropped, 10)
  }
}

private struct SeededGenerator: RandomNumberGenerator {
  var seed: UInt64
  mutating func next() -> UInt64 {
    seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return seed
  }
}

@MainActor
@Suite("Vision schedule execution", .tags(.easy))
struct WorkspaceVisionSchedulerUnitTestSuite {
  @Test("LUB-1029: Skips unprepared and overdue requests without catch up")
  func skipsUnpreparedAndOverdueRequestsWithoutCatchUp() async {
    var time = 0.0
    var ready = false
    var calls = 0
    let scheduler = WorkspaceVisionScheduler(
      now: { time }, random: { _ in 0 }, automaticTimer: false)
    _ = scheduler.synchronize(
      triggers: [.init(visionID: 1, periodMilliseconds: 10)], isReady: { _ in ready },
      execute: { _, _ in calls += 1 })
    scheduler.tick()
    expectEqual(scheduler.skipped, 1)
    ready = true
    time = 15
    scheduler.tick()
    expectEqual(scheduler.skipped, 2)
    expectEqual(calls, 0)
    time = 20
    scheduler.tick()
    for _ in 0..<10 { await Task.yield() }
    expectEqual(calls, 1)
    await scheduler.stop()
  }
  @Test("LUB-1029: Skips busy occurrences and waits on stop")
  func skipsBusyOccurrencesAndWaitsOnStop() async {
    var time = 0.0
    var calls = 0
    var resume: CheckedContinuation<Void, Never>?
    let scheduler = WorkspaceVisionScheduler(
      now: { time }, random: { _ in 0 }, automaticTimer: false)
    let generation = scheduler.synchronize(triggers: [.init(visionID: 1, periodMilliseconds: 10)]) {
      _, _ in
      calls += 1
      await withCheckedContinuation { resume = $0 }
    }
    scheduler.tick()
    while resume == nil { await Task.yield() }
    time = 20
    scheduler.tick()
    expectEqual(calls, 1)
    expectEqual(scheduler.skipped, 2)
    var didStop = false
    let stop = Task {
      await scheduler.stop()
      didStop = true
    }
    await Task.yield()
    expectTrue(!scheduler.isCurrent(generation))
    expectTrue(!didStop)
    resume?.resume()
    await stop.value
    expectTrue(didStop)
    expectEqual(scheduler.overruns, 1)
    time = 30
    scheduler.tick()
    expectEqual(calls, 1)
  }

  @Test("LUB-1029: Synchronization invalidates old generation without cancelling work")
  func synchronizationInvalidatesOldGenerationWithoutCancellingWork() async {
    var time = 0.0
    var resume: CheckedContinuation<Void, Never>?
    var cancelled = false
    let scheduler = WorkspaceVisionScheduler(
      now: { time }, random: { _ in 0 }, automaticTimer: false)
    let old = scheduler.synchronize(triggers: [.init(visionID: 1, periodMilliseconds: 10)]) {
      _, _ in
      await withCheckedContinuation { resume = $0 }
      cancelled = Task.isCancelled
    }
    scheduler.tick()
    while resume == nil { await Task.yield() }
    var ids: [Int64] = []
    let new = scheduler.synchronize(triggers: [.init(visionID: 2, periodMilliseconds: 10)]) {
      id, _ in ids.append(id)
    }
    scheduler.tick()
    expectTrue(!scheduler.isCurrent(old))
    expectTrue(scheduler.isCurrent(new))
    expectTrue(ids.isEmpty)
    resume?.resume()
    for _ in 0..<10 { await Task.yield() }
    time = 10
    scheduler.tick()
    for _ in 0..<10 { await Task.yield() }
    expectEqual(ids, [2])
    expectTrue(!cancelled)
    await scheduler.stop()
  }
}
