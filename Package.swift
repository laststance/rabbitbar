// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MyUsage",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "MyUsage", targets: ["MyUsage"])],
    dependencies: [
        // Reads Chrome's cookie store. Pinned exactly, with Package.resolved committed, because it sits on a
        // credential path: a newer release is reviewed before it is adopted.
        .package(url: "https://github.com/steipete/SweetCookieKit.git", exact: "0.6.0")
    ],
    targets: [
        .executableTarget(name: "MyUsage",
                          dependencies: [.product(name: "SweetCookieKit", package: "SweetCookieKit")]),
        .testTarget(name: "MyUsageTests", dependencies: ["MyUsage"], resources: [.copy("Fixtures")])
    ]
)
