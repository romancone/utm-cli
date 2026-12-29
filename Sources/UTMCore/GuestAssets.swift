import Foundation
import UTMBuildIdentity

/// The identity of this build of the library: fixed when it was compiled, not read from a checkout at run time.
public struct BuilderIdentity: Codable, Equatable {
    public static let version = "0.5.0"
    public let version: String
    public let commit: String?          // nil: built outside a Git checkout
    public let clean: Bool?             // nil: not known
    public static let current = BuilderIdentity(version: version, commit: { let c = String(cString: utm_builder_commit()); return c.isEmpty ? nil : c }(),
                                                clean: { let c = utm_builder_clean(); return c < 0 ? nil : c == 1 }())
    public var summary: String { "utm-cli \(version), builder \(commit ?? "of no recorded commit")\(clean == true ? "" : clean == false ? ", built with uncommitted changes" : ", clean state unknown")" }
}

/// One guest helper as it is staged: the name and mode it has in the guest, and its bytes. The helpers are
/// compiled into the library from `Resources/linux` and `Resources/macos`, where each file carries its guest's
/// name as a prefix so that no two resources have the same name.
public struct GuestAsset: Equatable {
    public let name: String
    public let mode: Int
    public let bytes: Data
    public var sha256: String { Digest.sha256(bytes) }
}

public enum GuestAssets {
    static func asset(_ name: String, _ mode: Int, _ bytes: [UInt8]) -> GuestAsset { GuestAsset(name: name, mode: mode, bytes: Data(bytes)) }

    /// Ubuntu and Debian share these.
    public static let linux: [GuestAsset] = [
        asset("facts.sh", 0o644, PackageResources.linux_facts_sh),
        asset("seal.sh", 0o644, PackageResources.linux_seal_sh),
        asset("utm-workspace", 0o755, PackageResources.linux_utm_workspace),
        asset("utm-workspace@.service", 0o644, PackageResources.linux_utm_workspace__service),
    ]
    public static let macos: [GuestAsset] = [
        asset("app-select", 0o755, PackageResources.macos_app_select),
        asset("app-start", 0o755, PackageResources.macos_app_start),
        asset("boot", 0o755, PackageResources.macos_boot),
        asset("feed.exp", 0o644, PackageResources.macos_feed_exp),
        asset("firstboot", 0o755, PackageResources.macos_firstboot),
        asset("guard.pf.conf", 0o644, PackageResources.macos_guard_pf_conf),
        asset("org.utm.base.app.plist", 0o644, PackageResources.macos_org_utm_base_app_plist),
        asset("org.utm.base.boot.plist", 0o644, PackageResources.macos_org_utm_base_boot_plist),
        asset("org.utm.base.firstboot.plist", 0o644, PackageResources.macos_org_utm_base_firstboot_plist),
        asset("org.utm.base.workspace.plist", 0o644, PackageResources.macos_org_utm_base_workspace_plist),
        asset("prepare.sh", 0o755, PackageResources.macos_prepare_sh),
        asset("seal.sh", 0o755, PackageResources.macos_seal_sh),
        asset("seed.sh", 0o644, PackageResources.macos_seed_sh),
        asset("selftest.sh", 0o755, PackageResources.macos_selftest_sh),
        asset("session", 0o755, PackageResources.macos_session),
        asset("sshd.conf", 0o644, PackageResources.macos_sshd_conf),
        asset("utm-base-desktop", 0o755, PackageResources.macos_utm_base_desktop),
        asset("utm-metal-shim", 0o755, PackageResources.macos_utm_metal_shim),
        asset("utm-workspace", 0o755, PackageResources.macos_utm_workspace),
    ]
    public static func named(_ name: String, in assets: [GuestAsset]) -> GuestAsset {
        guard let a = assets.first(where: { $0.name == name }) else { preconditionFailure("no guest helper named \(name)") }
        return a
    }
    /// Writes the helpers into a folder under their guest names and modes.
    public static func stage(_ assets: [GuestAsset], into folder: URL) throws {
        try Files.makeDirectory(folder, mode: 0o755)
        for a in assets { try Files.write(a.bytes, to: folder.appendingPathComponent(a.name), mode: a.mode) }
    }
    /// One digest over a set of helpers, computed as for a bundle, and the digest of each.
    public static func digest(_ assets: [GuestAsset]) -> (digest: String, files: [String: String]) {
        let entries = assets.map { Digest.TreeEntry(path: $0.name, sha256: $0.sha256) }.sorted { Array($0.path.utf8).lexicographicallyPrecedes(Array($1.path.utf8)) }
        return (Digest.treeDigest(of: entries), Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0.sha256) }))
    }
}
