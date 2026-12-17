// swift-tools-version: 6.2
import Foundation
import PackageDescription

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let rustLibDir = packageDir
    .deletingLastPathComponent()
    .appendingPathComponent("rust/target/debug")
    .path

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
                .unsafeFlags([
                    "-L", rustLibDir,
                    "-ldbx_ffi",
                    "-Xlinker", "-rpath",
                    "-Xlinker", rustLibDir,
                ])
            ]
        )
    ]
)
