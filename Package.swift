// swift-tools-version:5.9
import PackageDescription

// utm-cli: an independent command-line tool for stock UTM. Each concern is its own library so it can be tested alone:
// recipe resolution (Recipes), stock UTM automation (StockUTM), guest access (GuestAccess), the access policy and
// control service (AccessControl) and benchmarking (Bench). Builds with the Command Line Tools; no dependencies.
let package = Package(
    name: "utm-cli",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CLICore"),
        .target(name: "Recipes", dependencies: ["CLICore"]),
        .target(name: "StockUTM", dependencies: ["CLICore"]),
        .target(name: "GuestAccess", dependencies: ["CLICore", "StockUTM"]),
        .target(name: "AccessControl", dependencies: ["CLICore"]),
        .target(name: "Bench", dependencies: ["CLICore"]),
        .executableTarget(name: "utm-cli", dependencies: ["CLICore", "Recipes", "StockUTM", "GuestAccess", "AccessControl", "Bench"]),
        // Offline tests: no VM, no UTM, no network. Run with: swift run utm-cli-tests
        .executableTarget(name: "utm-cli-tests", dependencies: ["CLICore", "Recipes", "StockUTM", "GuestAccess", "AccessControl", "Bench"]),
    ]
)
