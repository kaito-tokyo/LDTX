# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1080 @LDTXWorkspaceAppletService
Feature: Record a Canvas from a Twitch Enhanced Broadcasting track

  @LUB-1080.1 @Unit
  Scenario: Reuse the track that matches the Canvas
    Given Twitch Enhanced Broadcasting tracks for both Canvases
    When a Canvas is recorded
    Then its recording reuses the first track of that Canvas with the Canvas encoding's size and frame rate

  @LUB-1080.2 @Unit
  Scenario: Encode the Canvas when no track matches
    Given no track of the recorded Canvas has the Canvas encoding's size and frame rate
    When the Canvas is recorded
    Then no track is reused and the Canvas keeps its own encoding

  @LUB-1080.3 @Unit
  Scenario: Announce the reused track's bit rate
    Given a Canvas recorded from a track
    When the recording's writer configuration is made
    Then it is the Canvas encoding's configuration with the track's bit rate
