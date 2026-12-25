// swift-tools-version:6.0
import PackageDescription

// utm-cli: the macOS image builder and VM control for stock UTM on Apple Silicon.
//   UTMCore   reusable host logic: build configuration, digests, SSH, seeds, seal record, manifests, building, copies, verification
//   StockUTM  the adapter to stock UTM (its scripting interface); UTMCore only knows the VMController protocol
//   UTMCLI    command handling for the utm-cli executable
// Builds with the Command Line Tools. One dependency: the TOML decoder that reads build.toml.
let package = Package(
    name: "utm-cli",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "utm-cli", targets: ["UTMCLI"])],
    dependencies: [.package(url: "https://github.com/dduan/TOMLDecoder", exact: "0.4.5")],
    targets: [
        .target(name: "UTMCore", dependencies: [.product(name: "TOMLDecoder", package: "TOMLDecoder")], swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "StockUTM", dependencies: ["UTMCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "UTMCLI", dependencies: ["UTMCore", "StockUTM"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "UTMCoreTests", dependencies: ["UTMCore", "StockUTM"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
