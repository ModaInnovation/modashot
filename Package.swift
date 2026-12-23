// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "modaShot",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/ModaInnovation/ModaKit.git", revision: "0949b8ff445244ee7cddfbbdc356f95e483f29b9"),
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
