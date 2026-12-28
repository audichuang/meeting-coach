// swift-tools-version: 5.9
//
//  Package.swift
//  WhisperCpp
//
//  Thin local package whose only job is to pull in whisper.cpp's official
//  prebuilt XCFramework as a binary target, so the Xcode project can link it
//  without vendoring ~50 MB of binaries into git.
//
//  The target is deliberately named `whisper` to match `whisper.xcframework`
//  inside the release archive, and the module it exports is also `whisper`
//  (see the framework's `module.modulemap`). App code guards on
//  `#if canImport(whisper)`.
//
//  Upgrading: bump the version in the URL, download the new asset and run
//  `swift package compute-checksum whisper-vX.Y.Z-xcframework.zip` (plain
//  SHA-256 of the zip) to replace `checksum`. A stale checksum fails during
//  package resolution, before anything compiles.
//

import PackageDescription

let package = Package(
    name: "WhisperCpp",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "whisper", targets: ["whisper"])
    ],
    targets: [
        .binaryTarget(
            name: "whisper",
            // The v1.9.6 release links to b5907. The version tag has no XCFramework asset.
            url: "https://github.com/ggml-org/whisper.cpp/releases/download/b5907/whisper-b5907-xcframework.zip",
            checksum: "2482ad38f3c8f25a0521d284c9ad3e5838aaa812f57c936f32624b9b7b1bc36c"
        )
    ]
)
