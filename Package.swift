// swift-tools-version:6.0
import PackageDescription

// utm-cli: the macOS image builder and VM control for stock UTM on Apple Silicon.
//   UTMCore   reusable host logic: inputs, digests, SSH, seeds, seal record, manifests, building, copies, verification
//   UTMStock  the adapter to stock UTM (its scripting interface); UTMCore only knows the VMController protocol
//   UTMCLI    command handling for the utm-cli executable
// Builds with the Command Line Tools. No dependencies.
let package = Package(
    name: "utm-cli",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "utm-cli", targets: ["UTMCLI"])],
    targets: [
        .target(name: "UTMCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "UTMStock", dependencies: ["UTMCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "UTMCLI", dependencies: ["UTMCore", "UTMStock"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "UTMCoreTests", dependencies: ["UTMCore", "UTMStock"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
