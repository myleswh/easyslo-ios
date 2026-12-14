// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "EasySLO",
    platforms: [.iOS(.v13), .macOS(.v12)],
    products: [.library(name: "EasySLO", targets: ["EasySLO"])],
    targets: [
        .target(name: "EasySLO", resources: [.process("PrivacyInfo.xcprivacy")]),
        .testTarget(name: "EasySLOTests", dependencies: ["EasySLO"])
    ]
)
