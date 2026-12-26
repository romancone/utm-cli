// swift-tools-version:6.0
import Foundation
import PackageDescription

// An external consumer of UTMCore: a package of its own that takes the library product of utm-cli at one exact
// revision and nothing else from it. It has its own adapter and runs without the CLI, the stock UTM adapter, the
// UTM application or a graphical session:
//
//   cd Tests/UTMCoreConsumer && swift test
//
// UTM_CLI_URL names another copy of the same repository, for example a local clone whose folder is named utm-cli.
// The revision stays the one below.
let repository = ProcessInfo.processInfo.environment["UTM_CLI_URL"] ?? "https://github.com/romancone/utm-cli"
let reviewedRevision = "c581560c2c6b95cc5fb354fa6074b9101676cadb"

let package = Package(
    name: "UTMCoreConsumer",
    platforms: [.macOS(.v15)],
    dependencies: [.package(url: repository, revision: reviewedRevision)],
    targets: [
        .testTarget(name: "ConsumerTests", dependencies: [.product(name: "UTMCore", package: "utm-cli")], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
