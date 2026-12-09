// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "bbama",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "bbama", targets: ["bbama"])
    ],
    targets: [
        .systemLibrary(
            name: "CBbamaCore",
            path: "Sources/CBbamaCore"
        ),
        .executableTarget(
            name: "bbama",
            dependencies: ["CBbamaCore"],
            path: "Sources/bbama",
            linkerSettings: [
                .unsafeFlags(["-Lcore/target/release"]),
                .linkedLibrary("bbama_core"),
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("QuickLookUI"),
                .linkedFramework("ServiceManagement")
            ]
        )
    ]
)
