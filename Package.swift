// swift-tools-version:6.0
import PackageDescription

// utm-cli: Ubuntu and macOS virtual machines for stock UTM on Apple Silicon.
//   UTMCore   the reusable library: artifact verification, catalog and plan, identities, instances and their
//             lifecycle through an adapter the caller supplies, readiness, benchmark, and the macOS builder.
//             It depends on neither of the other two and can be linked alone.
//   StockUTM  the adapter to stock UTM (its scripting interface)
//   UTMCLI    command handling for the utm-cli executable
// Builds with the Command Line Tools. One dependency: the TOML decoder that reads build.toml and the catalog.
let package = Package(
    name: "utm-cli",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "utm-cli", targets: ["UTMCLI"]), .library(name: "UTMCore", targets: ["UTMCore"])],
    dependencies: [.package(url: "https://github.com/dduan/TOMLDecoder", exact: "0.4.5")],
    targets: [
        .target(name: "UTMCore", dependencies: [.product(name: "TOMLDecoder", package: "TOMLDecoder")], swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "StockUTM", dependencies: ["UTMCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "UTMCLI", dependencies: ["UTMCore", "StockUTM"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "UTMCoreTests", dependencies: ["UTMCore", "StockUTM"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
