// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BarTune",
    platforms: [
        .macOS("14.2")
    ],
    products: [
        .executable(name: "BarTune", targets: ["BarTune"])
    ],
    targets: [
        .executableTarget(
            name: "BarTune",
            path: "Sources/BarTune"
        ),
        .testTarget(
            name: "BarTuneTests",
            dependencies: ["BarTune"],
            path: "Tests/BarTuneTests"
        ),
    ]
)
