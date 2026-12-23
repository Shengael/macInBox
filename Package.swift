// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MacInBox",
    platforms: [.macOS(.v14)],
    targets: [.executableTarget(name: "MacInBox")]
)
