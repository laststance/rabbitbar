// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "RabbitBar",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "RabbitBar", targets: ["RabbitBar"])],
    targets: [
        .executableTarget(name: "RabbitBar", resources: [.process("Resources")]),
        .testTarget(name: "RabbitBarTests", dependencies: ["RabbitBar"], resources: [.copy("Fixtures")])
    ]
)
