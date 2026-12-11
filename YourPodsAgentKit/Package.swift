// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "YourPodsAgentKit",
    platforms: [.macOS(.v26)],
    products: [.library(name: "YourPodsAgentKit", targets: ["YourPodsAgentKit"])],
    targets: [
        .target(name: "YourPodsAgentKit"),
        .testTarget(name: "YourPodsAgentKitTests", dependencies: ["YourPodsAgentKit"])
    ]
)
