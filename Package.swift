// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "BrightSSH",
    platforms: [.macOS(.v26)],
    dependencies: [
        // The only dependency. No traits, which leaves out its PNG library.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.6", traits: []),
    ],
    targets: [
        // All logic lives here, with no UI, so it can be tested from the command line.
        .target(name: "BrightCore"),
        .executableTarget(
            name: "BrightSSH",
            dependencies: ["BrightCore", .product(name: "SwiftTerm", package: "SwiftTerm")],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The small program ssh runs to ask for a password.
        .executableTarget(name: "bright-ssh-askpass", path: "Sources/Askpass"),
        .testTarget(name: "BrightCoreTests", dependencies: ["BrightCore"]),
        // Runs a throwaway sshd on localhost. Never touches ~/.ssh.
        .testTarget(name: "IntegrationTests", dependencies: ["BrightCore", "bright-ssh-askpass"]),
    ],
    swiftLanguageModes: [.v6]
)
