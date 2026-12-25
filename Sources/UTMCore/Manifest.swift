import Foundation

/// The local record of one sealed base, written next to the bundle. It holds no host path and no secret.
public struct BaseManifest: Codable {
    public struct Source: Codable { public let url, build, version, sha256: String; public let bytes: Int; public let checksum_check: String }
    public struct Config: Codable { public let file, sha256: String; public let source_repository_commit: String?; public let tools: BuilderPins.Tools }
    public struct Builder: Codable {
        public let commit: String?; public let uncommitted_files: Int?
        public let guest_assets_sha256: String            // one digest over every guest asset, as for a bundle
        public let guest_assets: [String: String]
    }
    public struct Host: Codable { public let macos, utm, model: String; public let memory_gib: Int; public let compiler, macos_sdk: String }
    public struct Guest: Codable {
        public let version, build, model, login_user: String
        public let seal_record: [String]                  // the guest's own record, read from the exported disk
        public let screen_sharing: String
    }
    public struct Shim: Codable {
        public let repository, commit, path: String
        public let source_files: [String: String]
        public let install_dir, launcher: String
        public let files: [String: String]
        public struct Verification: Codable {
            public let artifacts: String
            public let probe_without_shim, probe_with_shim: [String]
            public let probe: String                      // passed, failed, missing or error (...)
            public let host_ForceUnrestrictedDeviceFeatureLevel: String
        }
        public let verification: Verification
    }
    public struct Firewall: Codable { public let ruleset_sha256: String; public let loaded_rules: Int; public let verified: String }
    public struct ManualAction: Codable { public let action: String; public let waited_seconds: Int }
    public struct Hardware: Codable { public let architecture: String; public let cpu_cores, memory_mib, disk_gib: Int; public let backend, network: String }
    public struct Bundle: Codable {
        public let name, tree_sha256: String; public let bytes: Int; public let digest_method: String; public let files: [Digest.TreeEntry]
    }
    public let name, os, release, arch, revision, built_utc: String
    public let build_seconds: Int
    public let source: Source
    public let config: Config
    public let builder: Builder
    public let host: Host
    public let guest: Guest
    public let metal_shim: Shim
    public let firewall: Firewall
    public let copies: [String: String]              // what every copy is: its account, desktop and the one option
    public let manual_actions: [ManualAction]
    public let hardware: Hardware
    public let bundle: Bundle

    public static func url(forBundle bundle: URL) -> URL {
        bundle.deletingPathExtension().appendingPathExtension("manifest.json")
    }
    public static func load(forBundle bundle: URL) throws -> BaseManifest {
        let u = url(forBundle: bundle)
        guard Files.exists(u) else { throw UTMError("no manifest next to the bundle: \(u.path)") }
        do { return try Files.readJSON(BaseManifest.self, from: u) } catch { throw UTMError("\(u.lastPathComponent) is not a manifest of this builder: \(error)") }
    }
}

/// The builder's own source: its commit and whether the files that make up the builder differ from it.
public struct BuilderRevision: Equatable {
    public let commit: String?, uncommitted: Int?
    public static let paths = ["Package.swift", "Sources", "builder/macos"]
    public static func read(repository: URL, runner: CommandRunner) -> BuilderRevision {
        let head = runner.run("/usr/bin/git", ["-C", repository.path, "rev-parse", "HEAD"])
        guard head.ok else { return BuilderRevision(commit: nil, uncommitted: nil) }
        let status = runner.run("/usr/bin/git", ["--no-optional-locks", "-C", repository.path, "status", "--porcelain", "--"] + paths)
        return BuilderRevision(commit: head.out, uncommitted: status.ok ? status.out.split(separator: "\n").count : nil)
    }
}
