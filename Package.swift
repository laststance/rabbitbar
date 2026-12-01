// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MyUsage",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "MyUsage", targets: ["MyUsage"])],
    targets: [
        // Chrome keeps its cookies in SQLite; MyUsage reads them with the copy of SQLite that macOS ships.
        .executableTarget(name: "MyUsage", linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "MyUsageTests", dependencies: ["MyUsage"], resources: [.copy("Fixtures")])
    ]
)
