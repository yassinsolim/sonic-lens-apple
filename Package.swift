// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "SonicLens",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "SonicLensCore", targets: ["SonicLensCore"]),
        .executable(name: "sonic-lens-cli", targets: ["sonic-lens-cli"]),
    ],
    targets: [
        // Copied rather than processed: the MSL is compiled at run time, or ahead of time by
        // Scripts/build-metallib.sh.
        .target(name: "SonicLensShaders", resources: [.copy("Shaders")]),
        .target(name: "SonicLensCore", dependencies: ["SonicLensShaders"]),
        .executableTarget(name: "sonic-lens-cli", dependencies: ["SonicLensCore"]),
        .testTarget(name: "SonicLensTests", dependencies: ["SonicLensCore"]),
    ]
)
