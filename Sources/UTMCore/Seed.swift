import Foundation

public enum Profile: String, CaseIterable, Codable {
    case base, developer, desktop
    public var administrator: Bool { self != .base }
}

/// The first-boot seed of a copy: five lines of data. The guest reads them and owns every action.
/// The rules are the ones the guest's reader (builder/macos/guest/seed.sh) applies.
public struct Seed: Equatable {
    public static let volumeName = "UTMSEED"
    public static let fileName = "first-boot.seed"
    public let instanceID: String, hostname: String, profile: Profile, publicKey: String

    public init(hostname: String, profile: Profile, publicKey: String, instanceID: String = UUID().uuidString.lowercased()) throws {
        guard Names.valid(hostname) else { throw UTMError("use a host name of 1 to 63 lower-case letters, digits or hyphens: \(hostname)", code: 2) }
        guard let key = Seed.plainKey(publicKey) else { throw UTMError("a copy needs one plain Ed25519 public key, without options", code: 2) }
        self.instanceID = instanceID; self.hostname = hostname; self.profile = profile; self.publicKey = key
    }
    /// "ssh-ed25519 <68 base64 characters>" with an optional comment, which is dropped. Anything else is refused.
    public static func plainKey(_ line: String) -> String? {
        let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.range(of: "^ssh-ed25519 [A-Za-z0-9+/]{68}( [ -~]*)?$", options: .regularExpression) != nil else { return nil }
        return s.split(separator: " ").prefix(2).joined(separator: " ")
    }
    public var document: String { "utm-seed-v1\n\(instanceID)\n\(hostname)\n\(profile.rawValue)\n\(publicKey)\n" }

    /// An ISO 9660 image named UTMSEED holding the one document.
    public func writeImage(to iso: URL, scratch: URL, runner: CommandRunner) throws {
        let folder = scratch.appendingPathComponent("seed-\(UUID().uuidString)")
        try Files.makeDirectory(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Files.write(document, to: folder.appendingPathComponent(Seed.fileName), mode: 0o644)
        try? FileManager.default.removeItem(at: iso)
        try runner.require("making the seed image", "/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", Seed.volumeName, "-o", iso.path, folder.path])
    }
}
