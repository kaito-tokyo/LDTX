// swift-tools-version: 6.0
// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import PackageDescription

let package = Package(
  name: "LDTXEnhancedRTMP",
  platforms: [.macOS("27.0")],
  products: [
    // One framework holds every module, so that an app embeds the format module only once.
    .library(
      name: "LDTXEnhancedRTMP",
      type: .dynamic,
      targets: ["LDTXEnhancedRTMPFormat", "LDTXEnhancedRTMP", "LDTXEnhancedRTMPNetwork"])
  ],
  targets: [
    .target(
      name: "LDTXEnhancedRTMPFormat",
      path: "Sources/LDTXEnhancedRTMPFormat",
      exclude: ["docs"]),
    .target(
      name: "LDTXEnhancedRTMP",
      dependencies: ["LDTXEnhancedRTMPFormat"],
      path: "Sources/LDTXEnhancedRTMP",
      exclude: ["docs"]),
    // Network.framework only; on other platforms the module is empty.
    .target(
      name: "LDTXEnhancedRTMPNetwork",
      dependencies: ["LDTXEnhancedRTMP"],
      path: "Sources/LDTXEnhancedRTMPNetwork"),
    .testTarget(
      name: "LDTXEnhancedRTMPFormatTests",
      dependencies: ["LDTXEnhancedRTMPFormat"],
      path: "Tests/LDTXEnhancedRTMPFormatTests"),
    .testTarget(
      name: "LDTXEnhancedRTMPTests",
      dependencies: ["LDTXEnhancedRTMP", "LDTXEnhancedRTMPFormat"],
      path: "Tests/LDTXEnhancedRTMPTests"),
  ])
