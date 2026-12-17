// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "modaShot",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "modaShot")
    ],
    swiftLanguageModes: [.v5]
)
