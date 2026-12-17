// swift-tools-version: 6.0
// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import PackageDescription

let package = Package(
  name: "LDTXWebWidget",
  platforms: [.macOS("27.0")],
  products: [
    .library(
      name: "LDTXWebWidget",
      type: .dynamic,
      targets: ["LDTXWebWidget"])
  ],
  targets: [
    .target(
      name: "LDTXWebWidgetWire",
      path: "Sources/LDTXWebWidgetWire",
      exclude: ["docs"],
      publicHeadersPath: "include"),
    .target(
      name: "LDTXWebWidget",
      dependencies: ["LDTXWebWidgetWire"],
      path: "Sources/LDTXWebWidget",
      exclude: ["docs"],
      resources: [.copy("JavaScript")],
      linkerSettings: [.linkedFramework("WebKit")]),
    .testTarget(
      name: "LDTXWebWidgetTests",
      dependencies: ["LDTXWebWidget", "LDTXWebWidgetWire"],
      path: "Tests/LDTXWebWidgetTests"),
  ])
