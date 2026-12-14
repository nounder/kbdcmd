// swift-tools-version: 6.0
// The swift-tools-version declares the minimum version of Swift required to build this package.

import Foundation
import PackageDescription

func testingFrameworkDirectory() -> String? {
  let selection = Process()
  selection.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
  selection.arguments = ["--print-path"]
  selection.standardError = FileHandle.nullDevice
  let output = Pipe()
  selection.standardOutput = output
  do {
    try selection.run()
  } catch {
    return nil
  }
  let data = output.fileHandleForReading.readDataToEndOfFile()
  selection.waitUntilExit()
  guard selection.terminationStatus == 0 else { return nil }

  let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  let developerDirectory = URL(fileURLWithPath: path, isDirectory: true)
  return ["Platforms/MacOSX.platform/Developer/Library/Frameworks", "Library/Developer/Frameworks"]
    .map { developerDirectory.appendingPathComponent($0) }
    .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Testing.framework").path) }?
    .path
}

let testingFramework = testingFrameworkDirectory()
let testingSearchFlags = testingFramework.map { ["-F", $0] } ?? []
let testingRuntimeFlags = testingFramework.map { ["-Xlinker", "-rpath", "-Xlinker", $0] } ?? []

let package = Package(
  name: "kbdcmd",
  platforms: [.macOS("15.0")],
  products: [
    .library(name: "Core", targets: ["Core"]),
    .executable(name: "kbdcmd", targets: ["Terminal"]),
    .executable(name: "kbdcmd-app", targets: ["Desktop"]),
  ],
  dependencies: [
    .package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0")
  ],
  targets: [
    .target(
      name: "MeetingEchoDSP",
      path: "Sources/MeetingEchoDSP",
      exclude: ["SpeexDSP/COPYING", "SpeexDSP/README.md"],
      cSettings: [
        .headerSearchPath("SpeexDSP/include"),
        .define("FLOATING_POINT"),
        .define("USE_SMALLFT"),
        .define("EXPORT", to: ""),
      ]
    ),
    .target(
      name: "Core",
      dependencies: ["MeetingEchoDSP"],
      path: "Sources/Core"
    ),
    .executableTarget(
      name: "Terminal",
      dependencies: [
        "Core",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ],
      path: "Sources/Terminal"
    ),
    .executableTarget(
      name: "Desktop",
      dependencies: ["Core"],
      path: "Sources/Desktop",
      exclude: ["Resources"]
    ),
    .executableTarget(
      name: "kbdcmd-meeting-replay",
      dependencies: [
        "Core",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ],
      path: "Tests/MeetingReplay"
    ),
    // Runs the swift-testing suite as a plain executable (`swift run
    // kbdcmd-tests`): the Command Line Tools ship Testing.framework outside
    // SwiftPM's default search paths and lack the XCTest harness needed to
    // host a regular .testTarget bundle.
    .executableTarget(
      name: "kbdcmd-tests",
      dependencies: ["Core"],
      path: "Tests/CoreTests",
      swiftSettings: [.unsafeFlags(testingSearchFlags)],
      linkerSettings: [.unsafeFlags(testingSearchFlags + testingRuntimeFlags)]
    ),
  ],
  swiftLanguageModes: [.v5]
)
