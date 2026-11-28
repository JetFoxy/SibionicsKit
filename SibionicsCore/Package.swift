// swift-tools-version: 5.7
import PackageDescription

let package = Package(
    name: "SibionicsCore",
    platforms: [
        .iOS("17.6"),
        .macOS(.v13),
    ],
    products: [
        .library(name: "SibionicsCore", targets: ["SibionicsCore"]),
    ],
    targets: [
        .target(
            name: "SibionicsCore",
            exclude: ["Pipeline/Vendor/NOTICE"]
        ),
        .testTarget(
            name: "SibionicsCoreTests",
            dependencies: ["SibionicsCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
