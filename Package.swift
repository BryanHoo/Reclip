// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Reclip",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Reclip", targets: ["ReclipApp"]),
        .executable(name: "ReclipTestRunner", targets: ["ReclipTestRunner"]),
        .library(name: "ClipCore", targets: ["ClipCore"]),
        .library(name: "ClipStorage", targets: ["ClipStorage"]),
        .library(name: "ClipCapture", targets: ["ClipCapture"]),
        .library(name: "ClipEnrichment", targets: ["ClipEnrichment"]),
        .library(name: "ClipUI", targets: ["ClipUI"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.10.1")
    ],
    targets: [
        .target(
            name: "ClipCore",
            dependencies: [],
            path: "Sources/ClipCore"
        ),
        .target(
            name: "ClipStorage",
            dependencies: [
                "ClipCore",
                .product(name: "GRDB", package: "GRDB.swift")
            ],
            path: "Sources/ClipStorage"
        ),
        .target(
            name: "ClipCapture",
            dependencies: [
                "ClipCore",
                "ClipStorage"
            ],
            path: "Sources/ClipCapture"
        ),
        .target(
            name: "ClipEnrichment",
            dependencies: [
                "ClipCore",
                "ClipStorage"
            ],
            path: "Sources/ClipEnrichment"
        ),
        .target(
            name: "ClipUI",
            dependencies: [
                "ClipCore",
                "ClipStorage",
                "ClipCapture",
                "ClipEnrichment"
            ],
            path: "Sources/ClipUI"
        ),
        .executableTarget(
            name: "ReclipApp",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle"),
                "ClipCore",
                "ClipStorage",
                "ClipCapture",
                "ClipEnrichment",
                "ClipUI"
            ],
            path: "Sources/ReclipApp",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
            ]
        ),
        .executableTarget(
            name: "ReclipTestRunner",
            dependencies: [
                "ClipCore",
                "ClipStorage",
                "ClipCapture",
                "ClipEnrichment"
            ],
            path: "Sources/ReclipTestRunner"
        ),
        .testTarget(
            name: "ReclipTests",
            dependencies: [
                "ClipCore",
                "ClipStorage",
                "ClipCapture",
                "ClipEnrichment",
                "ClipUI"
            ],
            path: "Tests/ReclipTests"
        )
    ]
)
