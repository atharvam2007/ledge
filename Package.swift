// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Ledge",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Ledge", targets: ["Ledge"]),
    ],
    targets: [
        // UI-free core: activity model, providers, coordinator. Reusable later (command center).
        .target(name: "LedgeCore"),
        .executableTarget(name: "Ledge", dependencies: ["LedgeCore"]),
    ]
)
