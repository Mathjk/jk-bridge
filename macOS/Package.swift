// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "JKBridge",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "JKBridge", targets: ["JKBridge"])],
    targets: [
        .target(name: "BridgeKit"),
        .executableTarget(name: "JKBridgeSupervisor", dependencies: ["BridgeKit"]),
        .executableTarget(name: "JKBridge", dependencies: ["BridgeKit"]),
        .testTarget(name: "BridgeKitTests", dependencies: ["BridgeKit"])
    ]
)
