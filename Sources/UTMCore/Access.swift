import Foundation

/// Remote access to one instance for one person. The person is the fingerprint of the SSH public key they
/// supplied: one fingerprint has at most one instance and one instance at most one fingerprint at a time.
public struct Grant: Codable, Equatable {
    public var fingerprint: String       // SHA256:..., the identity of the remote user
    public var key: String               // "<type> <base64>", the public key itself
    public var label: String             // the operator's note of who this is
    public var instance: String
    public var instanceID: String        // the machine's identifier: a grant never follows a name to another machine
    public var created: String
    public var expires: String?          // nil: until revoked
    public var ended: String?            // when it was revoked or found expired
    public var reason: String?           // revoked, expired
    public var relayPort: Int            // loopback port of the Mac that carries this grant's stream to guest SSH

    /// A recorded expiry that cannot be read counts as passed: a grant is never valid for longer than was written.
    public func active(_ now: Date = Date()) -> Bool { ended == nil && (expires == nil || (expiry.map { now < $0 } ?? false)) }
    public var expiry: Date? { expires.flatMap(Grant.time) }
    public func state(_ now: Date = Date()) -> String { active(now) ? "active" : (reason ?? "expired") }
    public var until: String { expires ?? "revoked" }

    static func time(_ s: String) -> Date? { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f.date(from: s) }
    /// "30m", "2h", "7d" from now, or an ISO 8601 time. Only a time that is still ahead.
    public static func expiry(_ s: String, now: Date = Date()) -> Date? {
        let unit: [Character: Double] = ["m": 60, "h": 3600, "d": 86400]
        let limit = now.addingTimeInterval(3660 * 86400)      // ten years: beyond that the stamp could not be read back
        if let u = s.last, let seconds = unit[u], let n = Double(s.dropLast()), n > 0, n.isFinite, n * seconds < limit.timeIntervalSince(now) { return now.addingTimeInterval(n * seconds) }
        return time(s).flatMap { $0 > now && $0 < limit ? $0 : nil }
    }
}

public struct AccessKey: Equatable {
    public let type: String, data: String
    static let types: Set<String> = ["ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
                                     "sk-ssh-ed25519@openssh.com", "sk-ecdsa-sha2-nistp256@openssh.com"]
    /// Exactly one plain public-key line: a known type, base64 data, an optional comment. No options, no second line.
    public init?(line raw: String) {
        let lines = raw.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard lines.count == 1 else { return nil }
        let f = lines[0].split(separator: " ", omittingEmptySubsequences: true)
        guard f.count >= 2, AccessKey.types.contains(String(f[0])), (40...2000).contains(f[1].count),
              f[1].range(of: "^[A-Za-z0-9+/]+=*\\z", options: .regularExpression) != nil, Data(base64Encoded: String(f[1])) != nil else { return nil }
        type = String(f[0]); data = String(f[1])
    }
    public var line: String { "\(type) \(data)" }
    /// OpenSSH's own SHA-256 fingerprint of the key.
    public func fingerprint(runner: CommandRunner) -> String? {
        let r = runner.run("/usr/bin/ssh-keygen", ["-lf", "/dev/stdin"], input: Data((line + "\n").utf8), timeout: 10)
        return r.ok ? r.out.split(separator: " ").dropFirst().first.map(String.init).flatMap { $0.hasPrefix("SHA256:") ? $0 : nil } : nil
    }
}

/// What a remote user may send as the SSH command: one of four words and at most the instance's name. Anything
/// else is refused before it is looked at further; no shell ever sees it.
public struct ControlRequest: Equatable {
    public static let actions = ["status", "start", "stop", "restart"]
    public let action: String, instance: String?
    public static func parse(_ raw: String) -> ControlRequest? {
        guard raw.utf8.count <= 80, raw.range(of: "^[a-z0-9 -]*\\z", options: .regularExpression) != nil else { return nil }
        let t = raw.split(separator: " ").map(String.init)
        if t.isEmpty { return ControlRequest(action: "status", instance: nil) }
        guard t.count <= 2, actions.contains(t[0]), t.count == 1 || Names.valid(t[1]) else { return nil }
        return ControlRequest(action: t[0], instance: t.count == 2 ? t[1] : nil)
    }
}

/// The control endpoint: an ordinary OpenSSH server that the owner's account runs on one port, without root and
/// without touching Remote Login. `endpoint` is what a client dials: a LAN address, or the router's public
/// address when the owner forwards the port.
public struct AccessConfig: Codable, Equatable {
    public var port: Int, listen: String, endpoint: String, user: String
    public init(port: Int, listen: String, endpoint: String, user: String) { self.port = port; self.listen = listen; self.endpoint = endpoint; self.user = user }
    /// "<host>" or "<host>:<port>" as (host, port), the port defaulting to the listening one.
    public static func route(_ s: String, defaultPort: Int) -> (host: String, port: Int)? {
        let p = s.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard (1...2).contains(p.count), p[0].range(of: "^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\\z", options: .regularExpression) != nil else { return nil }
        guard p.count == 2 else { return (p[0], defaultPort) }
        return Int(p[1]).flatMap { (1...65535).contains($0) ? (p[0], $0) : nil }
    }
}

/// The owner's access state: `<data>/access`, private to the owner's account.
public struct AccessStore {
    public let directory: URL
    public init(_ data: DataRoot) { directory = data.root.appendingPathComponent("access") }
    func file(_ name: String) -> URL { directory.appendingPathComponent(name) }
    public var configFile: URL { file("config.json") }
    public var grantsFile: URL { file("grants.json") }
    public var hostKey: URL { file("host_key") }
    public var authorizedKeys: URL { file("authorized_keys") }
    public var sshdConfig: URL { file("sshd_config") }
    public var socket: URL { file("control.sock") }
    public var log: URL { file("serve.log") }
    public var sshdLog: URL { file("sshd.log") }

    public func config() -> AccessConfig? { try? Files.readJSON(AccessConfig.self, from: configFile) }
    public func grants() -> [Grant] { (try? Files.readJSON([Grant].self, from: grantsFile)) ?? [] }
    public func active(_ now: Date = Date()) -> [Grant] { grants().filter { $0.active(now) } }

    /// One writer at a time changes the grants, in this process or another.
    func change<T>(_ body: (inout [Grant]) throws -> T) throws -> T {
        try Files.makeDirectory(directory)
        let fd = open(file(".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0, flock(fd, LOCK_EX) == 0 else { if fd >= 0 { close(fd) }; throw UTMError("cannot lock \(directory.path)") }
        defer { flock(fd, LOCK_UN); close(fd) }
        // A history that is there and cannot be read is never replaced: the change is refused.
        var all: [Grant] = []
        if Files.exists(grantsFile) {
            do { all = try Files.readJSON([Grant].self, from: grantsFile) }
            catch { throw UTMError(.missingData, "the grants in \(grantsFile.path) cannot be read (\(error.localizedDescription)); nothing was changed") }
        }
        let before = all, result = try body(&all)
        if all != before { try Files.writeJSON(all, to: grantsFile) }
        return result
    }

    /// Assigns an instance to a key. Refused when the key already has an instance or the instance already has a
    /// key: an assignment is ended by revoking it, never by replacing it.
    public func grant(key: AccessKey, fingerprint: String, label: String, instance: String, instanceID: String, expires: Date?, now: Date = Date()) throws -> Grant {
        try change { all in
            if let g = all.first(where: { $0.active(now) && $0.fingerprint == fingerprint }) {
                throw UTMError(.conflictingInputs, "refused: the key \(fingerprint) is already assigned \(g.instance). One key has one instance; revoke that first")
            }
            if let g = all.first(where: { $0.active(now) && ($0.instance == instance || $0.instanceID == instanceID) }) {
                throw UTMError(.conflictingInputs, "refused: \(instance) is already assigned to the key \(g.fingerprint) (\(g.label)). One instance has one user; revoke that first")
            }
            // The same key on the same machine keeps its port, so the profile it was given stays valid. Otherwise a
            // port no earlier grant had: a connection of an ended grant can never reach another grant's stream.
            let taken = Set(all.map(\.relayPort))
            guard let port = all.last(where: { $0.fingerprint == fingerprint && $0.instanceID == instanceID })?.relayPort
                    ?? (42600...42999).first(where: { !taken.contains($0) && Network.freeLoopbackPort(in: $0...$0) != nil }) else { throw UTMError("no free loopback port for the grant") }
            let g = Grant(fingerprint: fingerprint, key: key.line, label: label, instance: instance, instanceID: instanceID, created: Stamp.iso(now),
                          expires: expires.map { Stamp.iso($0) }, ended: nil, reason: nil, relayPort: port)
            all.append(g)
            return g
        }
    }
    /// Ends the active grant of an instance or of a fingerprint. Returns it, or nil when there was none.
    public func end(_ which: String, reason: String, now: Date = Date()) throws -> Grant? {
        try change { all in
            // What has expired is marked first, so the entry found is the one that is valid now.
            for i in all.indices where all[i].ended == nil && !all[i].active(now) { all[i].ended = Stamp.iso(now); all[i].reason = "expired" }
            guard let i = all.firstIndex(where: { $0.active(now) && ($0.instance == which || $0.fingerprint == which) }) else { return nil }
            all[i].ended = Stamp.iso(now); all[i].reason = reason
            return all[i]
        }
    }
    /// Marks every grant whose time has passed as expired and returns those it marked.
    public func expire(_ now: Date = Date()) throws -> [Grant] {
        guard grants().contains(where: { $0.ended == nil && !$0.active(now) }) else { return [] }
        return try change { all in
            var out: [Grant] = []
            for i in all.indices where all[i].ended == nil && !all[i].active(now) { all[i].ended = Stamp.iso(now); all[i].reason = "expired"; out.append(all[i]) }
            return out
        }
    }
}

public enum AccessPolicy {
    /// The whole decision for a control request, as the reason it is denied or nil. Pure.
    public static func denial(_ r: ControlRequest, grant: Grant?, machine: (String) -> String?, now: Date = Date()) -> String? {
        guard let g = grant, g.active(now) else { return "no valid assignment for this key" }
        if let name = r.instance, name != g.instance { return "this key is assigned \(g.instance) only" }
        guard machine(g.instance)?.lowercased() == g.instanceID.lowercased() else { return "the assigned instance no longer exists" }
        return nil
    }

    static func local(_ d: Date) -> String { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMddHHmmss"; return f.string(from: d) }
    /// The endpoint's key list. `restrict` switches every SSH feature off; the forced command is the gate; the one
    /// forward allowed is the grant's own stream to its guest's SSH.
    public static func endpointKeys(_ grants: [Grant], gate: String, data: String, now: Date = Date()) -> String {
        grants.filter { $0.active(now) }.sorted { $0.created < $1.created }.map { g in
            var o = ["restrict", "port-forwarding", "permitopen=\"127.0.0.1:\(g.relayPort)\"", "command=\"\(gate) access gate \(g.fingerprint) --data \(data)\""]
            if let e = g.expiry { o.append("expiry-time=\"\(local(e))\"") }
            return "\(o.joined(separator: ",")) \(g.key) \(g.instance)\n"
        }.joined()
    }
    /// The mark of an entry the access service made in a guest's key list. Only entries that end with it are the
    /// service's to add, replace or remove.
    public static let guestMark = "utm-cli-access"
    public static func sshdConfig(_ c: AccessConfig, _ s: AccessStore) -> String {
        """
        # Written by utm-cli. A separate SSH server for remote VM control; it does not replace or change Remote Login.
        Port \(c.port)
        ListenAddress \(c.listen)
        HostKey \(s.hostKey.path)
        PidFile \(s.file("sshd.pid").path)
        AuthorizedKeysFile \(s.authorizedKeys.path)
        AllowUsers \(c.user)
        StrictModes yes
        UsePAM no
        AuthenticationMethods publickey
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        PermitRootLogin no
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
        MaxStartups 10:30:30
        LoginGraceTime 20
        ClientAliveInterval 15
        ClientAliveCountMax 4
        LogLevel VERBOSE

        """
    }

    public struct Profile {
        public let grant: Grant, user: String, route: (host: String, port: Int), endpointKey: String, guestKeys: [String], guestUser: String, guest: GuestKind
        /// The application's interfaces with their guest ports, and where its guide is. Empty for a bare guest.
        public var interfaces: [Interface] = []
        public var guide: String?
        /// False when the guest does not start the application at boot: the user then starts it in the guest.
        public var autostart = true
        public init(grant: Grant, user: String, route: (host: String, port: Int), endpointKey: String, guestKeys: [String], guestUser: String, guest: GuestKind,
                    interfaces: [Interface] = [], guide: String? = nil, autostart: Bool = true) {
            self.autostart = autostart
            self.grant = grant; self.user = user; self.route = route; self.endpointKey = endpointKey; self.guestKeys = guestKeys; self.guestUser = guestUser; self.guest = guest
            self.interfaces = interfaces; self.guide = guide
        }
    }
    /// What the remote user gets: three text files. OpenSSH settings and public host keys only: no private key,
    /// no password, no command that runs on their side.
    public static func profile(_ p: Profile) -> [String: String] {
        let n = p.grant.instance, control = "utm-endpoint-\(n)", guest = "utm-guest-\(n)"
        let desktop = p.guest == .ubuntu ? (port: 3389, what: "an RDP client at 127.0.0.1:13389") : (port: 5900, what: "vnc://127.0.0.1:15900 (Screen Sharing)")
        // One forward for each distinct guest port of the application, to the same number on the client.
        var ports: [Int] = []
        for i in p.interfaces where !ports.contains(i.guestPort) { ports.append(i.guestPort) }
        let tunnel = ports.isEmpty ? "" : """

        Host \(n)-app
          HostName 127.0.0.1
          Port \(p.grant.relayPort)
          User \(p.guestUser)
          HostKeyAlias \(guest)
          ProxyJump \(n)-control
          RequestTTY no
          ExitOnForwardFailure yes
        \(ports.map { "  LocalForward 127.0.0.1:\($0) 127.0.0.1:\($0)" }.joined(separator: "\n"))

        """
        // An application that nothing starts is started by the user, whether or not it has interfaces to forward.
        let manual = p.autostart || !ports.isEmpty ? "" : """

        The application in the guest does not start by itself. After  ssh -F ssh_config \(n)-control start  start it in the guest and leave that running:
          ssh -F ssh_config -t \(n) \(ShellQuote.quote(CopyManager.manualStart(p.guest)))

        """
        let application = ports.isEmpty ? manual : """

        The application in the guest. Its ports are private to the guest; they are reached through SSH only.
          1. ssh -F ssh_config \(n)-control start      start the VM\(p.autostart ? "; the guest starts the application" : "")
        \(p.autostart ? "" : "     This application does not start by itself. Start it in the guest and leave that running:\n       ssh -F ssh_config -t \(n) \(ShellQuote.quote(CopyManager.manualStart(p.guest)))")
          2. \(ports.map { "nc -z 127.0.0.1 \($0) && echo 'port \($0) is in use on this computer'" }.joined(separator: "; "))
                                                     nothing is printed when the port\(ports.count == 1 ? " is" : "s are") free
          3. ssh -F ssh_config -N \(n)-app             keep it running: it forwards \(ports.map { "127.0.0.1:\($0)" }.joined(separator: " and ")) to the guest
          4. Use these addresses on this computer:
        \(p.interfaces.map { "       \($0.name.padding(toLength: 10, withPad: " ", startingAt: 0)) \($0.address(clientPort: $0.guestPort))" }.joined(separator: "\n"))
          5. Ctrl-C ends the forward. ssh -F ssh_config \(n)-control stop      stops the VM
        If a port is in use, forward to another and use that number in the address:
          ssh -F ssh_config -N -L 127.0.0.1:<free port>:127.0.0.1:<port above> \(n)
        A first start downloads the application's model in the guest; until it is loaded the address answers with an error.
        \(p.guide.map { "Guide: \($0)" } ?? "")
        These application addresses are on this computer. The guest's desktop below is a separate service with its own port.

        """
        let config = """
        # utm-cli access profile for the instance "\(n)". OpenSSH settings only; review before use.
        # Route: this computer -> \(p.route.host):\(p.route.port) (the owner's control endpoint) -> the guest's own SSH.
        # Put the path of your own private key in IdentityFile. Use it from this folder: ssh -F ssh_config \(n)-control status

        Host \(n)-control
          HostName \(p.route.host)
          Port \(p.route.port)
          User \(p.user)
          HostKeyAlias \(control)
          RequestTTY no

        Host \(n)
          HostName 127.0.0.1
          Port \(p.grant.relayPort)
          User \(p.guestUser)
          HostKeyAlias \(guest)
          ProxyJump \(n)-control

        \(tunnel)
        Host \(n)-control \(n)\(ports.isEmpty ? "" : " \(n)-app")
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
        let hosts = "\(control) \(p.endpointKey)\n" + p.guestKeys.map { "\(guest) \($0)\n" }.joined()
        let readme = """
        Access to the instance "\(n)" for the key \(p.grant.fingerprint)
        Valid until: \(p.grant.until)
        Route: \(p.route.host):\(p.route.port) is the owner's control endpoint; the guest's SSH is reached through it.

        Before the first connection compare the two host-key fingerprints with the owner over another channel:
          ssh-keygen -lf known_hosts
        Host-key checking stays on. If SSH reports a changed host key, stop and ask the owner.

        Run these in this folder; only OpenSSH is needed:
          ssh -F ssh_config \(n)-control status      power, guest and application state
          ssh -F ssh_config \(n)-control start       start it and wait until the guest answers
          ssh -F ssh_config \(n)-control restart
          ssh -F ssh_config \(n)-control stop
          ssh -F ssh_config \(n)                     a shell in the guest, as its administrator \(p.guestUser)
          ssh -F ssh_config -N -L 127.0.0.1:<local port>:127.0.0.1:<port in the guest> \(n)
                                                     a tunnel to anything that listens in the guest
          ssh -F ssh_config -N -L 127.0.0.1:1\(desktop.port):127.0.0.1:\(desktop.port) \(n)
                                                     the guest's desktop, once it is switched on in the guest: \(desktop.what)
        \(application)

        The control endpoint gives no shell and no file transfer on the owner's Mac. Your private key stays on
        this computer. When the owner revokes the access or it expires, open connections close and new ones are refused.

        """
        return ["ssh_config": config, "known_hosts": hosts, "README.txt": readme]
    }
}

/// What remote control needs from whatever owns the instances. `CopyManager` is the implementation; a test
/// supplies its own.
public protocol InstanceControl {
    /// The machine identifier of the instance of that name, or nil when there is none.
    func machine(_ name: String) -> String?
    /// Power, guest and application, each on its own line.
    func report(_ name: String) throws -> [String]
    func power(_ name: String) -> String
    func startInstance(_ name: String) throws -> String
    func stopInstance(_ name: String) throws -> String
    func restartInstance(_ name: String) throws -> String
    /// Where the guest's SSH answers on the Mac's side right now.
    func guestSSH(_ name: String) -> (host: String, port: Int)?
    /// Brings the access service's own entry in the guest's key list in line with `grant` and leaves every other
    /// entry alone. Returns "in place", "written", "failed: <why>" when the guest answered and the list was left
    /// as it was, or nil when the guest does not answer.
    func setGuestKeys(_ name: String, grant: Grant?) -> String?
}

extension CopyManager: InstanceControl {
    public func machine(_ name: String) -> String? { (try? load(name))?.id }
    public func power(_ name: String) -> String { (try? load(name)).flatMap { try? vm.status($0.id) } ?? "unknown" }
    public func report(_ name: String) throws -> [String] {
        let d = try diagnose(name)
        func line(_ title: String, _ check: String) -> String { d.result(check).map { "\(title): \($0.outcome == .passed ? "ready" : $0.outcome == .failed ? "not ready" : "not checked") (\($0.detail))" } ?? "\(title): unknown" }
        return ["power: \(d.result("boot")?.values["power"] ?? "unknown")", line("guest", "ssh"), line("application", "service")]
    }
    public func startInstance(_ name: String) throws -> String {
        let r = try start(name)
        return "\(r.alreadyRunning ? "was running" : "started"); the guest answers on SSH after \(r.seconds) s\(r.application.map { "; application \($0)" } ?? "")"
    }
    public func stopInstance(_ name: String) throws -> String { try stop(name).description }
    public func restartInstance(_ name: String) throws -> String {
        let r = try restart(name)
        return "\(r.stop.description); started again, the guest answers on SSH after \(r.start.seconds) s"
    }
    public func guestSSH(_ name: String) -> (host: String, port: Int)? {
        // Read from the record alone: a new connection never waits for, or fails with, a question to the adapter.
        // A guest that is off simply does not answer there.
        guard let r = try? load(name), let s = try? ssh(r) else { return nil }
        return (s.host, s.port)
    }
    public func setGuestKeys(_ name: String, grant: Grant?) -> String? {
        guard let r = try? load(name), r.state == .ready, power(name) == "started", var s = try? ssh(r) else { return nil }
        s.acceptNewHostKey = false
        // A grant is written only into the machine it names: another machine of the same name gets no entry.
        let grant = grant.flatMap { $0.instance == name && $0.instanceID.lowercased() == r.id.lowercased() ? $0 : nil }
        // An Ubuntu guest keeps the list in its account; a macOS guest in a root-owned file its SSH server names.
        let script = GuestKeyList.script(file: r.kind == .ubuntu ? ".ssh/authorized_keys" : "/var/db/utm-base/authorized_keys", rootOwned: r.kind == .macos)
        // The script arrives on standard input and the key as two plain words, so nothing is quoted twice.
        let words = grant.map { ShellQuote.join($0.key.split(separator: " ").prefix(2).map(String.init)) } ?? ""
        switch s.run("sh -s -- \(words)", input: Data(script.utf8), timeout: 30) {
        case .exited(0, let out, _): return out.contains("written") ? "written" : "in place"
        case .exited(_, _, let err): return "failed: " + (err.split(separator: "\n").last.map(String.init) ?? "the guest's key list was not changed")
        case .transport: return nil
        }
    }
}

/// The one way a guest's SSH key list is changed: a script that runs inside the guest. It adds, replaces or removes
/// the access service's own entry, the line that ends with the mark, and nothing else. Every other line keeps its
/// bytes, options and order, with LF or CRLF endings and with or without a final newline. The new list is written
/// beside the old one and put in place by a rename, and only after the old one was read to its end: if reading or
/// preparing fails, the original is left as it is and the script fails with the reason on its last error line.
public enum GuestKeyList {
    /// Called as `sh -s -- <key type> <key data>` to assign that key, or `sh -s --` to remove the entry. Prints
    /// "in place" when nothing had to change and "written" when the list was replaced.
    public static func script(file: String, rootOwned: Bool, mark: String = AccessPolicy.guestMark) -> String {
        let place = rootOwned
            ? """
                as() { if sudo -n true 2>/dev/null; then sudo -n "$@"; else sudo -S -p '' "$@" < /var/db/utm-base/credential; fi; }
                as install -o root -g wheel -m 644 "$T" "$F.new" && as mv -f "$F.new" "$F" || { as rm -f "$F.new"; fail "$F could not be replaced"; }
            """
            : """
                P=$(stat -c %a "$F" 2>/dev/null || stat -f %Lp "$F") || fail "the mode of $F could not be read"
                N=$(mktemp "$F.XXXXXX") || fail "nothing can be written beside $F"
                # Written while it is still writable, given the list's own mode, then put in place.
                cat "$T" > "$N" && chmod "$P" "$N" && mv -f "$N" "$F" || fail "$F could not be replaced"
            """
        return """
        main() {
            F='\(file)'; M='\(mark)'; W=''; T=''; N=''
            [ $# -ge 2 ] && W="$1 $2 $M"
            fail() { echo "$1" >&2; [ -z "$T" ] || rm -f "$T" "$T.s"; [ -z "$N" ] || rm -f "$N"; exit 4; }
            [ -f "$F" ] || fail "$F is not there"
            T=$(mktemp) || fail "no temporary file"
            # Every line but the service's own, joined by newlines as they were; what was found goes to $T.s:
            # how many service lines, how many of them are the wanted one, and whether the last line was kept.
            awk -v m="$M" -v w="$W" -v s="$T.s" '
                { l = $0; sub(/\\r$/, "", l); sub(/[ \\t]+$/, "", l)
                  if (l ~ ("[ \\t]" m "$")) { n++; if (l == w) same++; kept = 0; next }
                  if (k++) printf "\\n"; printf "%s", $0; kept = 1 }
                END { print n + 0, same + 0, kept + 0 > s }' "$F" > "$T" || fail "$F could not be read"
            read n same kept < "$T.s" || fail "$F could not be prepared"
            if { [ -n "$W" ] && [ "$n" = 1 ] && [ "$same" = 1 ]; } || { [ -z "$W" ] && [ "$n" = 0 ]; }; then
                rm -f "$T" "$T.s"; echo "in place"; exit 0
            fi
            ended=1; [ -s "$F" ] && [ -n "$(tail -c 1 "$F")" ] && ended=0
            if [ -n "$W" ]; then
                { if [ -s "$T" ]; then printf '\\n'; fi; printf '%s\\n' "$W"; } >> "$T" || fail "the new list could not be prepared"
            elif [ -s "$T" ] && { [ "$kept" = 0 ] || [ "$ended" = 1 ]; }; then
                printf '\\n' >> "$T" || fail "the new list could not be prepared"
            fi
        \(place)
            rm -f "$T" "$T.s"; echo written
        }
        main "$@" < /dev/null

        """
    }
}
