// swift-tools-version: 6.2
import Foundation
import PackageDescription

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let rustTargetDir = packageDir
    .deletingLastPathComponent()
    .appendingPathComponent("rust/target")

func rustLinkerFlags(for profile: String) -> [String] {
    let rustLibDir = rustTargetDir.appendingPathComponent(profile).path
    return [
        "-L", rustLibDir,
        "-ldbx_ffi",
        "-Xlinker", "-rpath",
        "-Xlinker", rustLibDir,
    ]
}

let package = Package(
    name: "DBXNative",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(name: "DBXNative", targets: ["DBXNative"])
    ],
    targets: [
        .target(
            name: "CdbxFFI",
            path: "Sources/CdbxFFI",
            publicHeadersPath: "include"
        ),
        .target(
            name: "DBXFFI",
            dependencies: ["CdbxFFI"],
            path: "Sources/DBXFFI",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "DBXNative",
            dependencies: ["DBXFFI"],
            path: "Sources/DBXNative",
            linkerSettings: [
                .unsafeFlags(rustLinkerFlags(for: "debug"), .when(configuration: .debug)),
                .unsafeFlags(rustLinkerFlags(for: "release"), .when(configuration: .release))
            ]
        )
    ]
)
