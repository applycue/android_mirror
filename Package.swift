// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AndroidMirror",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "AndroidMirror", targets: ["AndroidMirror"])
    ],
    targets: [
        .executableTarget(
            name: "AndroidMirror",
            path: "Sources/AndroidMirror",
            resources: [
                .copy("Resources/android-mirror-server.jar")
            ]
        ),
        .testTarget(
            name: "AndroidMirrorTests",
            dependencies: ["AndroidMirror"],
            path: "Tests/AndroidMirrorTests"
        )
    ]
)
