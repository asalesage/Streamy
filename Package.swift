// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Streamy",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Streamy", targets: ["Streamy"]),
        .executable(name: "streamy-service", targets: ["streamy-service"]),
        .executable(name: "streamy-relay", targets: ["streamy-relay"]),
        .executable(name: "mock-obs", targets: ["mock-obs"]),
    ],
    targets: [
        .target(name: "CDeckLink", linkerSettings: [.linkedFramework("CoreFoundation")]),
        .target(name: "StreamyCore", dependencies: ["CDeckLink"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "Streamy", dependencies: ["StreamyCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "streamy-service", dependencies: ["StreamyCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "streamy-relay", dependencies: ["StreamyCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "mock-obs", dependencies: ["StreamyCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "core-checks", dependencies: ["StreamyCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
