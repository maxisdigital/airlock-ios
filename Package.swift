// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Airlock",
    platforms: [
        .iOS(.v14)
    ],
    products: [
        .library(name: "Airlock", targets: ["Airlock"])
    ],
    dependencies: [
        .package(url: "https://github.com/adobe/aepsdk-core-ios.git", from: "5.0.0")
    ],
    targets: [
        .target(
            name: "Airlock",
            dependencies: [
                .product(name: "AEPCore", package: "aepsdk-core-ios"),
                .product(name: "AEPServices", package: "aepsdk-core-ios")
            ],
            path: "Sources/Airlock"
        ),
        .testTarget(
            name: "AirlockTests",
            dependencies: ["Airlock"],
            path: "Tests/AirlockTests"
        )
    ]
)
