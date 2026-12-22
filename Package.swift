// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "modaShot",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    dependencies: [
        // Head of ModaKit PR #9. Repin to the release tag once it is merged.
        .package(url: "https://github.com/ModaInnovation/ModaKit.git", revision: "2a0bbf8aae22b4f6a497d9e6e95b747b7a429d60"),
    ],
    targets: [
        .executableTarget(
            name: "modaShot",
            dependencies: [
                .product(name: "ModaDesign", package: "ModaKit"),
                .product(name: "ModaAppCore", package: "ModaKit"),
                .product(name: "ModaUpdate", package: "ModaKit"),
                .product(name: "ModaHotKey", package: "ModaKit"),
                .product(name: "ModaPermissions", package: "ModaKit"),
                .product(name: "ModaDiagnostics", package: "ModaKit"),
            ],
            path: "Sources/modaShot"
        ),
        .testTarget(
            name: "modaShotTests",
            dependencies: [
                "modaShot",
                .product(name: "ModaDesign", package: "ModaKit"),
                .product(name: "ModaAppCore", package: "ModaKit"),
                .product(name: "ModaUpdate", package: "ModaKit"),
                .product(name: "ModaHotKey", package: "ModaKit"),
                .product(name: "ModaPermissions", package: "ModaKit"),
                .product(name: "ModaDiagnostics", package: "ModaKit"),
            ],
            path: "Tests",
            exclude: ["run.sh"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
