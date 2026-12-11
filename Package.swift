// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "YourPods",
    platforms: [
        .iOS(.v18),
        .macOS(.v26)
    ],
    products: [
        .library(name: "YourPods", targets: ["YourPods"]),
    ],
    targets: [
        .target(
            name: "YourPods",
            path: "YourPods/YourPods"
        ),
    ],
    swiftLanguageModes: [.v6]
)
