// swift-tools-version:6.0
import PackageDescription

// utm-cli: Ubuntu, Debian and macOS virtual machines for stock UTM on Apple Silicon.
//   UTMCore   the reusable library: the builders of the three bases with their guest helpers, artifact
//             verification, catalog and plan, identities, instances and their lifecycle through an adapter the
//             caller supplies, the workspace, readiness and benchmark. It depends on neither of the other two
//             and can be linked alone.
//   StockUTM  the adapter to stock UTM (its scripting interface)
//   UTMCLI    command handling for the utm-cli executable
// Builds with the Command Line Tools. One dependency: the TOML decoder that reads build.toml and the catalog.

// The builder's identity is fixed here, when the package is built: the commit of this checkout and whether it had
// uncommitted changes. UTMCore reports it in every build record, so a base names the exact builder it came from
// without anyone looking at a checkout later. Build with `--scratch-path` outside the checkout (docs/release.md):
// a build folder inside it counts as a change.
let git = Context.gitInformation
let identity: [CSetting] = [
    .define("UTM_BUILDER_COMMIT", to: "\"\(git?.currentCommit ?? "")\""),
    .define("UTM_BUILDER_CLEAN", to: git.map { $0.hasUncommittedChanges ? "0" : "1" } ?? "-1"),
]

let package = Package(
    name: "utm-cli",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "utm-cli", targets: ["UTMCLI"]), .library(name: "UTMCore", targets: ["UTMCore"])],
    dependencies: [.package(url: "https://github.com/dduan/TOMLDecoder", exact: "0.4.5")],
    targets: [
        .target(name: "UTMBuildIdentity", path: "Sources/UTMCore/BuildIdentity", cSettings: identity),
        .target(name: "UTMCore", dependencies: ["UTMBuildIdentity", .product(name: "TOMLDecoder", package: "TOMLDecoder")],
                exclude: ["BuildIdentity"],
                // The guest helpers are compiled into the library, so the installed program and any other consumer
                // of UTMCore build a base without a checkout or a resource bundle next to them.
                resources: [.embedInCode("Resources/linux"), .embedInCode("Resources/macos")],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "StockUTM", dependencies: ["UTMCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "UTMCLI", dependencies: ["UTMCore", "StockUTM"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "UTMCoreTests", dependencies: ["UTMCore", "StockUTM"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
