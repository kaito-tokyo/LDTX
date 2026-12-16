// swift-tools-version: 6.0
// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import PackageDescription

let package = Package(
  name: "LDTXEnhancedRTMP",
  platforms: [.macOS("27.0")],
  products: [
    .library(
      name: "LDTXEnhancedRTMPFormat",
      type: .dynamic,
      targets: ["LDTXEnhancedRTMPFormat"])
  ],
  targets: [
    .target(
      name: "LDTXEnhancedRTMPFormat",
      path: "Sources/LDTXEnhancedRTMPFormat",
      exclude: ["docs"]),
    .testTarget(
      name: "LDTXEnhancedRTMPFormatTests",
      dependencies: ["LDTXEnhancedRTMPFormat"],
      path: "Tests/LDTXEnhancedRTMPFormatTests"),
  ])
