# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1023 @LDTXVision
Feature: Recognize text and classify images

  @LUB-1023.1 @Integration
  Scenario: Recognize text using configured languages
    Environment constraint: GitHub Actions skips this scenario's real OCR
    integration suites because hosted arm64 runners cannot execute Vision OCR.
    The local and Xcode Cloud suites keep real recognition enabled. Skipping in
    GitHub Actions does not count as a successful recognition run.

    Given a known text image and an OCR configuration on a supported backend
    When text recognition completes
    Then the returned text matches the fixture's expected text

  @LUB-1023.2 @Integration
  Scenario: Honor classifier image preprocessing metadata
    Given an image classifier declaring scaleFit preprocessing metadata
    When the classifier is prepared
    Then image preprocessing uses scale-to-fit rather than center crop

  @LUB-1023.3 @Integration
  Scenario: Reject a non-classifier model
    Given a feature extractor without predicted labels and class probabilities
    When the image classifier service is constructed
    Then construction fails before classification is attempted

  @LUB-1023.4 @Integration
  Scenario: Bound recognition snapshots and honor subsampling
    Given a 1920 by 1080 input image and a single-slot frame copier
    When a snapshot is requested with subsampling rate 2
    Then the snapshot is 960 by 540 pixels
    And another copy is unavailable until that snapshot is released

  @LUB-1023.5 @Unit
  Scenario: Keep only the most recently used compiled classifiers
    Given a cache directory holding more compiled models than the cache limit
    When a newly compiled model is stored
    Then only the newest models up to the limit remain, including the new one
