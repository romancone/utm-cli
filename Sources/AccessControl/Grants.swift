import Foundation
import CLICore

/// One person's public key, bound to one VM, to explicit rights and to an expiry. Control rights (what the person may
/// ask the Mac to do with the VM) and guest rights (what the key may do inside the guest) are separate lists.
public struct Grant: Codable, Equatable {
    public var id: String
    public var label: String
    public var instance: String           // instance name
    public var instanceID: String         // the VM's stable identifier; a grant never follows a name to another VM
    public var keyType: String
    public var keyData: String            // base64 public key
    public var fingerprint: String
    public var control: [String]          // subset of Grant.controlActions
    public var guest: [String]            // subset of Grant.guestRights
    public var created: String
    public var expires: String
    public var revoked: String?
    public var relayPort: Int             // loopback port of the Mac that carries this grant's stream to guest SSH

    public init(id: String, label: String, instance: String, instanceID: String, keyType: String, keyData: String, fingerprint: String, control: [String], guest: [String],
                created: String, expires: String, revoked: String?, relayPort: Int) {
        self.id = id; self.label = label; self.instance = instance; self.instanceID = instanceID; self.keyType = keyType; self.keyData = keyData; self.fingerprint = fingerprint
        self.control = control; self.guest = guest; self.created = created; self.expires = expires; self.revoked = revoked; self.relayPort = relayPort
    }
    public static let controlActions = ["status", "start", "stop", "restart"]
    public static let guestRights = ["shell", "desktop", "api"]
    public var expiry: Date { Clock.parse(expires) ?? .distantPast }
    public func active(_ now: Date = Date()) -> Bool { revoked == nil && now < expiry }
    public func state(_ now: Date = Date()) -> String { revoked != nil ? "revoked" : (now < expiry ? "active" : "expired") }
}

public struct PublicKey: Equatable {
    public let type: String, data: String
    static let types: Set<String> = ["ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "sk-ssh-ed25519@openssh.com", "sk-ecdsa-sha2-nistp256@openssh.com"]
    /// Exactly one plain public-key line: a known type, base64 data, an optional comment. No options, no second line.
    public init?(line raw: String) {
        let lines = raw.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard lines.count == 1 else { return nil }
        let f = lines[0].split(separator: " ", omittingEmptySubsequences: true)
        guard f.count >= 2, PublicKey.types.contains(String(f[0])), f[1].count >= 40, f[1].count <= 2000,
              f[1].range(of: "^[A-Za-z0-9+/]+=*$", options: .regularExpression) != nil, Data(base64Encoded: String(f[1])) != nil else { return nil }
        type = String(f[0]); data = String(f[1])
    }
    public var fingerprint: String {
        let r = Shell.run("/usr/bin/ssh-keygen", ["-lf", "/dev/stdin"], input: "\(type) \(data)\n", timeout: 10)
        return r.stdout.split(separator: " ").dropFirst().first.map(String.init) ?? ""
    }
}

public struct ControlRequest: Equatable {
    public let action: String; public let instance: String?
    public init(action: String, instance: String?) { self.action = action; self.instance = instance }
    /// What a remote person may send as the SSH command: one known word and at most one instance name.
    /// Anything else is refused before it is looked at further: no shell ever sees it.
    public static func parse(_ raw: String) -> ControlRequest? {
        guard raw.utf8.count <= 80, raw.range(of: "^[a-z0-9 -]*$", options: .regularExpression) != nil else { return nil }
        let t = raw.split(separator: " ").map(String.init)
        if t.isEmpty { return ControlRequest(action: "help", instance: nil) }
        guard t.count <= 2, (Grant.controlActions + ["help", "whoami"]).contains(t[0]) else { return nil }
        if t.count == 2 { guard Names.valid(t[1]) else { return nil } }
        return ControlRequest(action: t[0], instance: t.count == 2 ? t[1] : nil)
    }
}

public enum Decision: Equatable { case allow, deny(String) }

public enum Policy {
    /// The whole access decision for a control request. Pure: the same inputs always give the same answer.
    public static func authorize(_ r: ControlRequest, grant: Grant?, instanceExists: (String, String) -> Bool, now: Date = Date()) -> Decision {
        guard let g = grant else { return .deny("unknown grant") }
        if g.revoked != nil { return .deny("this grant was revoked") }
        guard now < g.expiry else { return .deny("this grant expired at \(g.expires)") }
        if let name = r.instance, name != g.instance { return .deny("this grant is for the VM \(g.instance) only") }
        guard instanceExists(g.instance, g.instanceID) else { return .deny("the VM of this grant no longer exists") }
        if r.action == "help" || r.action == "whoami" { return .allow }
        guard g.control.contains(r.action) else { return .deny("this grant does not include \(r.action)") }
        return .allow
    }

    /// The line for the control endpoint's authorized_keys. `restrict` switches every SSH feature off; the forced
    /// command is the gate; the only forward allowed is the grant's own fixed stream to the guest's SSH.
    public static func controlLine(_ g: Grant, gate: String, home: String) -> String {
        var o = ["restrict"]
        if !g.guest.isEmpty { o += ["port-forwarding", "permitopen=\"127.0.0.1:\(g.relayPort)\""] }
        // The gate is told where the owner's state folder is: sshd starts it with a clean environment.
        o += ["command=\"\(gate) gate \(g.id) --home \(home)\"", "expiry-time=\"\(Clock.sshExpiry(g.expiry))\""]
        return "\(o.joined(separator: ",")) \(g.keyType) \(g.keyData) utm-cli-grant-\(g.id)"
    }
    public static func controlKeys(_ grants: [Grant], gate: String, home: String, now: Date = Date()) -> String {
        grants.filter { $0.active(now) }.sorted { $0.id < $1.id }.map { controlLine($0, gate: gate, home: home) + "\n" }.joined()
    }

    /// The line for the guest's granted keys. Separate from the control line on purpose: the guest's SSH server
    /// authenticates the person again, with its own host key and its own limits.
    public static func guestLine(_ g: Grant, desktopPort: Int, apiPort: Int, nologin: String) -> String? {
        guard !g.guest.isEmpty else { return nil }
        var o = ["restrict"]
        if g.guest.contains("shell") { o.append("pty") }
        var opens: [String] = []
        if g.guest.contains("desktop") { opens.append("permitopen=\"127.0.0.1:\(desktopPort)\"") }
        if g.guest.contains("api") { opens.append("permitopen=\"127.0.0.1:\(apiPort)\"") }
        if !opens.isEmpty { o.append("port-forwarding"); o += opens }
        if !g.guest.contains("shell") { o.append("command=\"\(nologin)\"") }
        o.append("expiry-time=\"\(Clock.sshExpiryMinute(g.expiry))\"")
        return "\(o.joined(separator: ",")) \(g.keyType) \(g.keyData) utm-cli-grant-\(g.id)"
    }
    public static func guestKeys(_ grants: [Grant], instanceID: String, desktopPort: Int, apiPort: Int, nologin: String, now: Date = Date()) -> String {
        grants.filter { $0.instanceID == instanceID && $0.active(now) }.sorted { $0.id < $1.id }
            .compactMap { guestLine($0, desktopPort: desktopPort, apiPort: apiPort, nologin: nologin) }.map { $0 + "\n" }.joined()
    }
}

/// The control endpoint: an ordinary OpenSSH server that the owner's account runs on one port, without root and
/// without touching Remote Login or the system's SSH configuration.
public struct ControlConfig: Codable, Equatable {
    public var port: Int
    public var listen: String             // address to listen on, "0.0.0.0" for a router forward
    public var endpointHost: String       // what a client dials: the public address, a LAN name or a tailnet name
    public var endpointPort: Int
    public var user: String               // the owner's account name; the only account this server can log in
    public init(port: Int, listen: String, endpointHost: String, endpointPort: Int, user: String) { self.port = port; self.listen = listen; self.endpointHost = endpointHost; self.endpointPort = endpointPort; self.user = user }
}

public struct AccessPaths {
    public let dir: URL
    public init(_ home: Home) { dir = home.access }
    public var config: URL { dir.appendingPathComponent("config.json") }
    public var grants: URL { dir.appendingPathComponent("grants.json") }
    public var hostKey: URL { dir.appendingPathComponent("host_key") }
    public var authorizedKeys: URL { dir.appendingPathComponent("authorized_keys") }
    public var sshdConfig: URL { dir.appendingPathComponent("sshd_config") }
    public var socket: URL { dir.appendingPathComponent("control.sock") }
    public var pid: URL { dir.appendingPathComponent("serve.pid") }
    public var sshdPid: URL { dir.appendingPathComponent("sshd.pid") }
    public var log: URL { dir.appendingPathComponent("serve.log") }
    public var sessions: URL { dir.appendingPathComponent("sessions.json") }
}

public enum Render {
    public static func sshdConfig(_ c: ControlConfig, _ p: AccessPaths) -> String {
        """
        # Written by utm-cli. A separate SSH server for remote VM control; it does not replace or change Remote Login.
        Port \(c.port)
        ListenAddress \(c.listen)
        HostKey \(p.hostKey.path)
        PidFile \(p.sshdPid.path)
        AuthorizedKeysFile \(p.authorizedKeys.path)
        AllowUsers \(c.user)
        StrictModes yes
        UsePAM no
        PubkeyAuthentication yes
        AuthenticationMethods publickey
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        HostbasedAuthentication no
        PermitRootLogin no
        PermitEmptyPasswords no
        AllowTcpForwarding local
        GatewayPorts no
        AllowAgentForwarding no
        AllowStreamLocalForwarding no
        X11Forwarding no
        PermitTunnel no
        PermitTTY no
        PermitUserRC no
        PermitUserEnvironment no
        Subsystem sftp /usr/bin/false
        MaxAuthTries 3
        MaxSessions 4
        MaxStartups 10:30:30
        LoginGraceTime 20
        ClientAliveInterval 15
        ClientAliveCountMax 4
        LogLevel VERBOSE

        """
    }

    public struct ProfileInput {
        public let grant: Grant, config: ControlConfig, controlHostKey: String, guestHostKey: String, guestUser: String, guestAlias: String, controlAlias: String
        public let desktopPort: Int, apiPort: Int, desktopKind: String, controlFingerprint: String, guestFingerprint: String
        public init(grant: Grant, config: ControlConfig, controlHostKey: String, guestHostKey: String, guestUser: String, guestAlias: String, controlAlias: String,
                    desktopPort: Int, apiPort: Int, desktopKind: String, controlFingerprint: String, guestFingerprint: String) {
            self.grant = grant; self.config = config; self.controlHostKey = controlHostKey; self.guestHostKey = guestHostKey; self.guestUser = guestUser; self.guestAlias = guestAlias
            self.controlAlias = controlAlias; self.desktopPort = desktopPort; self.apiPort = apiPort; self.desktopKind = desktopKind; self.controlFingerprint = controlFingerprint; self.guestFingerprint = guestFingerprint
        }
    }
    /// The connection profile handed to the client: three text files. Declarative OpenSSH settings and two public
    /// host keys; no private key, no password, no command to run, no hook.
    public static func profile(_ i: ProfileInput) -> [String: String] {
        let n = i.grant.instance
        var conf = """
        # utm-cli connection profile for the VM "\(n)". Grant \(i.grant.id), valid until \(i.grant.expires).
        # Review before use: it holds only OpenSSH settings. Put your own private key path in IdentityFile.
        # Use it from this folder:  ssh -F ssh_config \(n)-control status

        Host \(n)-control
          HostName \(i.config.endpointHost)
          Port \(i.config.endpointPort)
          User \(i.config.user)
          HostKeyAlias \(i.controlAlias)
          RequestTTY no

        """
        if !i.grant.guest.isEmpty {
            conf += """

            Host \(n)
              HostName 127.0.0.1
              Port \(i.grant.relayPort)
              User \(i.guestUser)
              HostKeyAlias \(i.guestAlias)
              ProxyJump \(n)-control

            """
        }
        conf += """

        Host \(n)-control \(n)
          IdentityFile ~/.ssh/id_ed25519
          IdentitiesOnly yes
          UserKnownHostsFile ./known_hosts
          GlobalKnownHostsFile /dev/null
          StrictHostKeyChecking yes
          PasswordAuthentication no
          KbdInteractiveAuthentication no
          ForwardAgent no
          ForwardX11 no
          ServerAliveInterval 15
          ServerAliveCountMax 4

        """
        var kh = "\(i.controlAlias) \(i.controlHostKey)\n"
        if !i.grant.guest.isEmpty { kh += "\(i.guestAlias) \(i.guestHostKey)\n" }
        var readme = """
        Connection profile for the VM "\(n)"
        ====================================
        Grant \(i.grant.id) for the key \(i.grant.fingerprint)
        Valid until \(i.grant.expires). Control: \(i.grant.control.isEmpty ? "none" : i.grant.control.joined(separator: ", ")). Guest: \(i.grant.guest.isEmpty ? "none" : i.grant.guest.joined(separator: ", ")).

        Before the first connection, confirm these two fingerprints with the owner over another channel
        (a call, a message you already trust). They must match what the owner reads out:

          control endpoint   \(i.controlFingerprint)
          guest SSH          \(i.grant.guest.isEmpty ? "not part of this grant" : i.guestFingerprint)

        Check what this folder pins:   ssh-keygen -lf known_hosts
        Host-key checking stays on. If SSH ever reports a changed host key, stop and ask the owner.

        Commands (run them in this folder; only OpenSSH is needed):

          ssh -F ssh_config \(n)-control status        state of the VM
          ssh -F ssh_config \(n)-control start         start it and wait until it is ready
          ssh -F ssh_config \(n)-control restart
          ssh -F ssh_config \(n)-control stop

        """
        if i.grant.guest.contains("shell") { readme += "  ssh -F ssh_config \(n)                       shell in the guest\n" }
        if i.grant.guest.contains("api") {
            readme += "  ssh -F ssh_config -N -L 127.0.0.1:18080:127.0.0.1:\(i.apiPort) \(n)      llama.cpp API on http://127.0.0.1:18080 while this runs\n"
        }
        if i.grant.guest.contains("desktop") {
            // A local port of its own per grant: a viewer that saved a password for another VM at the same local
            // address would otherwise send that one and fail without asking.
            let local = (i.desktopKind == "rdp" ? 13000 : 15000) + i.grant.relayPort % 1000
            readme += "  ssh -F ssh_config -N -L 127.0.0.1:\(local):127.0.0.1:\(i.desktopPort) \(n)      desktop tunnel; then open "
            readme += i.desktopKind == "rdp" ? "an RDP viewer at 127.0.0.1:\(local)\n" : "vnc://127.0.0.1:\(local) (Screen Sharing)\n"
            readme += "  The desktop asks for its own user name and password. The owner gives them to you separately; they are not your SSH key.\n"
        }
        readme += "\nYour private key never leaves your computer. Nothing here needs to be installed, and nothing listens on your side\nexcept the loopback ports you open with -L.\n"
        return ["ssh_config": conf, "known_hosts": kh, "README.txt": readme]
    }
}

public struct GrantStore {
    public let paths: AccessPaths
    public init(_ paths: AccessPaths) { self.paths = paths }
    public func all() -> [Grant] { Store.read([Grant].self, paths.grants) ?? [] }
    public func save(_ g: [Grant]) throws { try Store.write(g, paths.grants) }
    public func find(_ id: String) -> Grant? { all().first { $0.id == id } }
    public func config() -> ControlConfig? { Store.read(ControlConfig.self, paths.config) }
}
