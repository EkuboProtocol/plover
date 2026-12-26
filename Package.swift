// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Plover",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Plover", targets: ["Plover"])],
    targets: [
        .target(name: "CWalletTransport", linkerSettings: [.linkedLibrary("curl")]),
        .target(name: "SeedBridge", cSettings: [.headerSearchPath("polyseed/include"), .define("POLYSEED_STATIC")], linkerSettings: [.linkedLibrary("z"), .linkedFramework("CoreFoundation")]),
        .target(name: "WalletKit", dependencies: ["CWalletTransport", "SeedBridge"]),
        .executableTarget(name: "Plover", dependencies: ["WalletKit"]),
        .executableTarget(name: "WalletChecks", dependencies: ["WalletKit"], path: "Tests/WalletKitTests")
    ],
    swiftLanguageModes: [.v5]
)
