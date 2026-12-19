# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1006 @LDTXTaskQueue
Feature: LDTXTaskQueue sequence and finish work

  @LUB-1006.1 @Integration
  Scenario: Run event tasks in FIFO order
    Given an event queue whose first task has not called its completion
    When a second task is enqueued
    Then the second task starts only after the first task completes

  @LUB-1006.2 @Integration
  Scenario: Discard pending tasks on stop
    Given an event queue with a running task and pending tasks
    When stop is requested
    Then the running task observes its stop token and the pending tasks complete as discarded

  @LUB-1006.3 @Integration
  Scenario: Reject work after a stall
    Given an event queue whose running task has stalled
    When more tasks are enqueued
    Then every pending and new task is rejected without blocking another queue
