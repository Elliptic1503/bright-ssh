// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "BrightSSH",
    platforms: [.macOS(.v26)],
    targets: [
        // All logic lives here, with no UI, so it can be tested from the command line.
        .target(name: "BrightCore"),
        .executableTarget(
            name: "BrightSSH",
            dependencies: ["BrightCore"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(name: "BrightCoreTests", dependencies: ["BrightCore"]),
        // Runs a throwaway sshd on localhost. Never touches ~/.ssh.
        .testTarget(name: "IntegrationTests", dependencies: ["BrightCore"]),
    ],
    swiftLanguageModes: [.v6]
)
