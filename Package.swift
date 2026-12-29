// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SSHine",
    platforms: [.macOS(.v26)],
    dependencies: [
        // The only dependency. No traits, which leaves out its PNG library.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.6", traits: []),
    ],
    targets: [
        // All logic lives here, with no UI, so it can be tested from the command line.
        .target(name: "SSHineCore"),
        .executableTarget(
            name: "SSHine",
            dependencies: ["SSHineCore", .product(name: "SwiftTerm", package: "SwiftTerm")],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The small program ssh runs to ask for a password.
        .executableTarget(name: "sshine-askpass", path: "Sources/Askpass"),
        .testTarget(name: "SSHineCoreTests", dependencies: ["SSHineCore"]),
        // Runs a throwaway sshd on localhost. Never touches ~/.ssh.
        .testTarget(name: "IntegrationTests", dependencies: ["SSHineCore", "sshine-askpass"]),
    ],
    swiftLanguageModes: [.v6]
)
