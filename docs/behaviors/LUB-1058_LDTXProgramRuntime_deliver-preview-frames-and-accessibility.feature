# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1058 @LDTXProgramRuntime
Feature: deliver preview frames and accessibility

  @LUB-1058.1 @Integration
  Scenario: Bound slow preview consumers
    Given a frame mailbox with an in-flight delivery and several newer frames
    When the consumer resumes
    Then pending frames coalesce to the latest frame and another mailbox still receives execution time

  @LUB-1058.2 @Integration
  Scenario: Drain frame subscriptions on cancellation
    Given a frame subscription with pending and in-flight delivery
    When the subscription is cancelled or its runtime is released
    Then pending work is dropped and cancellation waits for in-flight delivery before releasing captures

  @LUB-1058.3 @Integration
  Scenario: Render independent paired previews
    Given different Landscape and Portrait compositions sharing a preview surface
    When preview regions are laid out and rendered
    Then aspect ratios, equal heights, and the gap are preserved without overwriting neighboring regions

  @LUB-1058.4 @Integration
  Scenario: Read current pixels only for accessibility image requests
    Given an accessible preview with current canvas content
    When accessibility queries metadata or requests image data
    Then metadata queries avoid GPU readback and image requests return current pixels for the selected canvas

  @LUB-1058.5 @UIComponent
  Scenario: Keep preview identity and canvas selection stable
    Given a represented paired preview
    When selection or its parent view changes
    Then the same preview remains addressable and selection actions target the requested canvas

  @LUB-1058.7 @Integration
  Scenario: Stop an output that would miss a Program frame
    Given an output subscribed to a Program runtime with the every-frame delivery policy
    When the output or the renderer falls behind for no more than half a second
    Then every frame is still delivered in order
    When the output or the renderer falls more than half a second behind, or a render fails beyond the retries for a GPU reset
    Then the subscription ends and reports the cause once, so the output stops with that error instead of skipping frames
    And a preview subscription keeps receiving the latest frame

  @LUB-1058.8 @Integration
  Scenario: Respect each Canvas's chroma location in the paired preview
    Given adjacent preview regions with different NV12 chroma locations
    When the preview renders the frames at their original size or scaled
    Then each region places color transitions according to its own source grid
    And an untagged frame uses the centered grid

  @LUB-1058.9 @Integration
  Scenario: Start an output while frames from a previous Program are pending
    Given the renderer still has frames from a screen Program
    When the user switches Programs and starts a new output
    Then the recording and stream begin with the new Program
    And any existing output still receives the earlier frames in order

  @LUB-1058.10 @Unit
  Scenario: Preserve a pending preview key frame when the first output starts
    Given a preview key frame is waiting for the renderer
    When the first output subscribes
    Then the preview keeps its key frame without consuming the output's lag allowance
    And a new timeline discards any pending preview key frame from the old timeline
