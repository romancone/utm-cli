import Foundation

/// The Metal capability shim: the pinned source, built and checked with its own scripts on this Mac.
/// The guest never holds a compiler; what is built here is what every copy carries.
public struct ShimBuild: Codable, Equatable {
    public static let guestDirectory = "/usr/local/lib/utm-base/metal-shim"
    public static let launcher = "/usr/local/bin/utm-metal-shim"
    public static let library = "LumeMetalCapabilities-arm64.dylib"
    public static let artifacts = ["LumeMetalCapabilities-arm64.dylib", "LumeMetalCapabilities-arm64e.dylib", "metal-capabilities"]

    public let sourceFiles: [String: String]     // digests of the files the build used
    public let files: [String: String]           // digests of what is installed in the guest
    public let compiler: String, sdk: String

    public var libraryDigest: String { files[ShimBuild.library] ?? "" }
}

public struct ShimBuilder {
    public let runner: CommandRunner
    public init(runner: CommandRunner) { self.runner = runner }

    /// The compiler the build needs, or the reason it cannot run.
    public func toolchain() throws -> (compiler: String, sdk: String) {
        let clang = runner.run("/usr/bin/xcrun", ["clang", "--version"], timeout: 60)
        let sdk = runner.run("/usr/bin/xcrun", ["--show-sdk-version"], timeout: 60)
        guard clang.ok, sdk.ok, let first = clang.out.split(separator: "\n").first else {
            throw UTMError("the Metal capability shim needs Apple's compiler and an SDK on this Mac: install the Command Line Tools (xcode-select --install)")
        }
        return (String(first), sdk.out)
    }
    /// Fetches the pinned commit into `source`, builds into `output` and adds the notices.
    public func build(_ pin: BuildInputs.Shim, source: URL, output: URL, logs: URL) throws -> ShimBuild {
        let tools = try toolchain()
        let git = "/usr/bin/git"
        try runner.require("git init", git, ["init", "-q", source.path])
        try runner.require("git remote", git, ["-C", source.path, "remote", "add", "origin", pin.repository])
        try runner.require("git sparse-checkout", git, ["-C", source.path, "sparse-checkout", "set", pin.path])
        try runner.require("fetching the shim source at \(pin.commit)", git, ["-C", source.path, "fetch", "-q", "--depth", "1", "--filter=blob:none", "origin", pin.commit], timeout: 600)
        try runner.require("git checkout", git, ["-C", source.path, "checkout", "-q", "FETCH_HEAD"], timeout: 300)
        let head = try runner.require("git rev-parse", git, ["-C", source.path, "rev-parse", "HEAD"]).out
        guard head == pin.commit else { throw UTMError("the shim source is at \(head), not at the pinned commit \(pin.commit)") }
        let project = source.appendingPathComponent(pin.path)
        let used = ["LICENSE", "Scripts/build.sh", "Scripts/verify.sh", "Sources/LumeMetalCapabilities.m", "Tests/metal-capabilities.m"]
        for f in used where !Files.exists(project.appendingPathComponent(f)) { throw UTMError("the shim source has no \(f) at \(pin.path)") }
        try Files.makeDirectory(output, mode: 0o755)
        // The upstream scripts are run as they are; their output is kept as evidence.
        let built = runner.run("/bin/sh", [project.appendingPathComponent("Scripts/build.sh").path, output.path], timeout: 900)
        try? Files.write(built.stdout + built.stderr, to: logs.appendingPathComponent("shim-build.txt"), mode: 0o644)
        guard built.ok else { throw UTMError("the shim did not build: \(built.err)") }
        let verified = runner.run("/bin/sh", [project.appendingPathComponent("Scripts/verify.sh").path, "--no-build", output.path], timeout: 300)
        try? Files.write(verified.stdout + verified.stderr, to: logs.appendingPathComponent("shim-verify.txt"), mode: 0o644)
        guard verified.ok else { throw UTMError("the shim failed its own artifact verification: \(verified.err.isEmpty ? verified.out : verified.err)") }
        try FileManager.default.copyItem(at: project.appendingPathComponent("LICENSE"), to: output.appendingPathComponent("LICENSE"))
        try Files.write("repository=\(pin.repository)\ncommit=\(pin.commit)\npath=\(pin.path)\n", to: output.appendingPathComponent("SOURCE"), mode: 0o644)
        var sources: [String: String] = [:], files: [String: String] = [:]
        for f in used { sources[f] = try Digest.sha256(project.appendingPathComponent(f)) }
        for f in try Files.regularFiles(below: output) { files[f] = try Digest.sha256(output.appendingPathComponent(f)) }
        for a in ShimBuild.artifacts where files[a] == nil { throw UTMError("the shim build did not produce \(a)") }
        return ShimBuild(sourceFiles: sources, files: files, compiler: tools.compiler, sdk: tools.sdk)
    }
}

/// The two defined outcomes of the guest's launcher (utm-metal-shim), and everything else.
public enum ProbeOutcome: Equatable {
    case passed            // exit 0: the shim is active and the device answers
    case failed            // exit 70: the launcher's own "capability probe failed"
    case missing           // exit 69: the shim is not installed
    case error(String)     // no SSH connection, or any other status: not a probe result
    public static func from(_ outcome: RemoteOutcome) -> ProbeOutcome {
        switch outcome {
        case .exited(0, _, _): return .passed
        case .exited(70, _, _): return .failed
        case .exited(69, _, _): return .missing
        case .exited(let s, _, _): return .error("unexpected exit \(s)")
        case .transport(let m): return .error("no SSH connection: \(m)")
        }
    }
    public var label: String {
        switch self { case .passed: return "passed"; case .failed: return "failed"; case .missing: return "missing"; case .error(let m): return "error (\(m))" }
    }
}
