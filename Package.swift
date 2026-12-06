// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CM170Monitor",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "CM170Monitor", targets: ["CM170Monitor"])
    ],
    targets: [
        .executableTarget(
            name: "CM170Monitor",
            path: "Sources/CM170Monitor"
        )
    ]
)
