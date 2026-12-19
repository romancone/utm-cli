import Foundation
import CLICore

/// What utm-cli knows about a guest system. Everything guest-specific is here, so adding a guest is one entry.
public struct GuestProfile: Equatable {
    public let guest: String, backend: String, user: String
    public let shutdown: String, verify: String, devicePrefix: String, modelDirectory: String, sha256: String
    public let grants: String, desktop: String, desktopPort: Int, apiPort: Int, desktopKind: String, serverLog: String

    public static func named(_ guest: String) -> GuestProfile? {
        switch guest {
        case "ubuntu-26.04": return GuestProfile(guest: guest, backend: "QEMU", user: "llama", shutdown: "sudo -n systemctl poweroff", verify: "/usr/local/bin/llama-verify",
            devicePrefix: "Vulkan0 (Virtio-GPU Venus", modelDirectory: "/srv/llama/models", sha256: "sha256sum", grants: "sudo -n /usr/local/sbin/utm-access-grants",
            desktop: "sudo -n /usr/local/sbin/utm-desktop", desktopPort: 3389, apiPort: 8080, desktopKind: "rdp", serverLog: "sudo -n journalctl -u llama-server -b --no-pager -o cat")
        case "macos-27": return GuestProfile(guest: guest, backend: "Apple", user: "llama", shutdown: "sudo -n /sbin/shutdown -h now", verify: "/usr/local/bin/llama-verify",
            devicePrefix: "MTL0 (Apple Paravirtual device)", modelDirectory: "Models", sha256: "shasum -a 256", grants: "sudo -n /usr/local/sbin/utm-access-grants",
            desktop: "sudo -n /usr/local/sbin/utm-desktop", desktopPort: 5900, apiPort: 8080, desktopKind: "vnc", serverLog: "cat $HOME/Library/Logs/llama-server.log")
        default: return nil
        }
    }
}

public struct Endpoint: Equatable { public let host: String; public let port: Int; public init(host: String, port: Int) { self.host = host; self.port = port } }

/// OpenSSH with a pinned host key and one identity. Host-key checking is never switched off.
public struct SSHClient {
    public let user: String, endpoint: Endpoint, key: URL, knownHosts: URL, alias: String
    public init(user: String, endpoint: Endpoint, key: URL, knownHosts: URL, alias: String) { self.user = user; self.endpoint = endpoint; self.key = key; self.knownHosts = knownHosts; self.alias = alias }

    public var baseOptions: [String] {
        ["-i", key.path, "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none", "-o", "BatchMode=yes", "-o", "PreferredAuthentications=publickey",
         "-o", "PasswordAuthentication=no", "-o", "KbdInteractiveAuthentication=no", "-o", "UserKnownHostsFile=\(knownHosts.path)", "-o", "GlobalKnownHostsFile=/dev/null",
         "-o", "StrictHostKeyChecking=yes", "-o", "HostKeyAlias=\(alias)", "-o", "ConnectTimeout=6", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3", "-o", "LogLevel=ERROR", "-F", "/dev/null"]
    }
    public var sshArguments: [String] { baseOptions + ["-p", String(endpoint.port), "\(user)@\(endpoint.host)"] }

    public func run(_ command: String, input: Data? = nil, timeout: TimeInterval = 240) -> ProcessResult {
        Shell.run("/usr/bin/ssh", sshArguments + [command], input: input, timeout: timeout)
    }
    public func run(_ command: String, input: String, timeout: TimeInterval = 240) -> ProcessResult { run(command, input: Data(input.utf8), timeout: timeout) }
    public func copy(local: URL, remote: String, timeout: TimeInterval = 1800) -> ProcessResult {
        Shell.run("/usr/bin/scp", ["-q"] + baseOptions + ["-P", String(endpoint.port), local.path, "\(user)@\(endpoint.host):\(remote)"], timeout: timeout)
    }
    public var hasPinnedKey: Bool { ((try? String(contentsOf: knownHosts, encoding: .utf8)) ?? "").contains("\(alias) ssh-ed25519 ") }
    /// First contact: the host key is read once on the Mac's own loopback or private NAT network and pinned.
    /// Later contacts must present the same key or they fail.
    @discardableResult public func pinHostKeyIfAbsent() -> Bool {
        if hasPinnedKey { return true }
        let r = Shell.run("/usr/bin/ssh-keyscan", ["-T", "5", "-p", String(endpoint.port), "-t", "ed25519", endpoint.host], timeout: 10)
        guard let line = r.stdout.split(separator: "\n").first(where: { $0.contains(" ssh-ed25519 ") }) else { return false }
        let f = line.split(separator: " "); guard f.count >= 3 else { return false }
        try? Store.writeData(Data("\(alias) ssh-ed25519 \(f[2])\n".utf8), knownHosts)
        return true
    }
    public func hostKeyFingerprint() -> String {
        Shell.run("/usr/bin/ssh-keygen", ["-lf", knownHosts.path]).stdout.split(separator: "\n").first.map { $0.split(separator: " ").dropFirst().first.map(String.init) ?? "" } ?? ""
    }
    public func hostKeyLine() -> String? {
        ((try? String(contentsOf: knownHosts, encoding: .utf8)) ?? "").split(separator: "\n").first { $0.hasPrefix("\(alias) ssh-ed25519 ") }.map { String($0.split(separator: " ").dropFirst().joined(separator: " ")) }
    }

    public enum PasswordPolicy: String { case disabled, enabled, unknown }
    /// Asks the server which methods it offers to a client that presents nothing, and reads the server's effective
    /// configuration over the key session. Both must say "keys only"; anything unclear is `unknown`, never a pass.
    public func passwordPolicy() -> (PasswordPolicy, String) {
        let probe = Shell.run("/usr/bin/ssh", ["-v", "-F", "/dev/null", "-o", "PreferredAuthentications=none", "-o", "PubkeyAuthentication=no", "-o", "BatchMode=yes", "-o", "NumberOfPasswordPrompts=0",
            "-o", "UserKnownHostsFile=\(knownHosts.path)", "-o", "GlobalKnownHostsFile=/dev/null", "-o", "StrictHostKeyChecking=yes", "-o", "HostKeyAlias=\(alias)", "-o", "ConnectTimeout=6",
            "-p", String(endpoint.port), "\(user)@\(endpoint.host)", "true"], timeout: 20)
        let offered = SSHClient.offeredMethods(probe.stderr)
        let eff = run("sudo -n /usr/sbin/sshd -T -C user=\(user),host=localhost,addr=127.0.0.1 2>/dev/null || sudo -n sshd -T 2>/dev/null", timeout: 30).stdout
        return SSHClient.judge(offered: offered, effective: eff)
    }
    public static func offeredMethods(_ verbose: String) -> [String]? {
        for line in verbose.split(separator: "\n").reversed() {
            if let r = line.range(of: "Authentications that can continue: ") { return line[r.upperBound...].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
            if let r = line.range(of: "Permission denied ("), let e = line.range(of: ")", range: r.upperBound..<line.endIndex) { return line[r.upperBound..<e.lowerBound].split(separator: ",").map { String($0) } }
        }
        return nil
    }
    public static func judge(offered: [String]?, effective: String) -> (PasswordPolicy, String) {
        func setting(_ k: String) -> String? { effective.split(separator: "\n").first { $0.lowercased().hasPrefix(k + " ") }.map { String($0.split(separator: " ").last ?? "") } }
        let pa = setting("passwordauthentication"), ki = setting("kbdinteractiveauthentication")
        guard let offered else { return (.unknown, "the server did not say which methods it offers") }
        let detail = "offers \(offered.joined(separator: ",")); passwordauthentication=\(pa ?? "?") kbdinteractiveauthentication=\(ki ?? "?")"
        if offered.contains("password") || offered.contains("keyboard-interactive") || pa == "yes" || ki == "yes" { return (.enabled, detail) }
        guard pa == "no", ki == "no", offered == ["publickey"] else { return (.unknown, detail) }
        return (.disabled, detail)
    }
}

/// Address of a guest on UTM's shared (NAT) network, from the Mac's DHCP lease file.
public enum NATLease {
    public static func address(forMAC mac: String, leases: String? = nil) -> String? {
        let text = leases ?? ((try? String(contentsOfFile: "/var/db/dhcpd_leases", encoding: .utf8)) ?? "")
        let want = mac.lowercased().split(separator: ":").map { String(Int($0, radix: 16) ?? 0, radix: 16) }.joined(separator: ":")
        var ip: String?, found: String?
        for raw in text.split(separator: "\n") {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("ip_address=") { ip = String(l.dropFirst(11)) }
            if l.hasPrefix("hw_address="), l.hasSuffix(",\(want)") { found = ip }
            if l == "}" { ip = nil }
        }
        return found
    }
}

/// The access seed of one instance: a small read-only disk image that carries the owner's public key.
public enum AccessSeed {
    public static func keyBlock(_ publicKeys: [String]) -> String { "\n#UTMSEED-BEGIN v1\n" + publicKeys.joined(separator: "\n") + "\n#UTMSEED-END\n" }
    /// Makes a new key pair and seed image in `directory`. Nothing is reused from another instance.
    public static func create(in directory: URL, comment: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let key = directory.appendingPathComponent("key")
        guard !fm.fileExists(atPath: key.path) else { throw CLIError("an access key already exists in \(directory.path)") }
        guard Shell.run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", comment, "-f", key.path]).ok else { throw CLIError("cannot make an SSH key") }
        let stage = directory.appendingPathComponent("seed-stage")
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        let pub = try String(contentsOf: directory.appendingPathComponent("key.pub"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        try keyBlock([pub]).write(to: stage.appendingPathComponent("authorized_keys"), atomically: true, encoding: .utf8)
        let seed = directory.appendingPathComponent("seed.iso")
        let r = Shell.run("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", "UTMSEED", "-o", seed.path, stage.path])
        guard r.ok, fm.fileExists(atPath: seed.path) else { throw CLIError("cannot make the access seed: \(r.stderr)") }
    }
}
