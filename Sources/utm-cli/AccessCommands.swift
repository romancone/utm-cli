import Foundation
import CLICore
import Recipes
import StockUTM
import GuestAccess
import AccessControl

let accessUsage = """
utm-cli access: remote control of one VM for people you choose. Owner commands, run on the Mac that has the VM.

  utm-cli access init --port <port> --endpoint <address[:port]> [--listen <address>]
        one-time setup: a host key and the settings of a separate SSH server on that port. Nothing starts yet,
        and Remote Login, the firewall and the router are not touched. Forward the port on your router yourself.
  utm-cli access serve                      run the control service in this terminal (Ctrl-C stops it)
  utm-cli access service install|uninstall|status      keep it running in your login session (a LaunchAgent)
  utm-cli access fingerprint                the control endpoint's host key, to read out to a client
  utm-cli access grant <instance> --key <public-key-file> --label <who> --expires <30m|2h|7d|ISO time>
        [--control status,start,stop,restart] [--guest shell,desktop,api]
  utm-cli access list | show <grant>
  utm-cli access profile <grant> --output <folder>     the reviewable connection profile for the client
  utm-cli access sessions                   open streams, per grant
  utm-cli access disconnect <grant>         cut the grant's open streams; the grant stays valid
  utm-cli access revoke <grant>             end the grant now: streams cut, keys removed on the Mac and in the guest
"""

func ownerCall(_ op: String, _ extra: [String: String] = [:], quiet: Bool = false) -> Int32? {
    var req = ["type": "owner", "op": op]; req.merge(extra) { $1 }
    return ControlSocket.call(path: AccessPaths(home).socket.path, request: req, line: { if !quiet { out("  " + $0) } })
}

func controlKeyLine(_ p: AccessPaths) throws -> (line: String, fingerprint: String) {
    guard let pub = try? String(contentsOf: p.hostKey.appendingPathExtension("pub"), encoding: .utf8) else { throw CLIError("remote control is not set up. Run: utm-cli access init") }
    let f = pub.split(separator: " "); guard f.count >= 2 else { throw CLIError("the control host key is unreadable") }
    let fp = Shell.run("/usr/bin/ssh-keygen", ["-lf", p.hostKey.appendingPathExtension("pub").path]).stdout.split(separator: " ").dropFirst().first.map(String.init) ?? ""
    return ("\(f[0]) \(f[1])", fp)
}

func afterGrantChange(_ p: AccessPaths, _ store: GrantStore) {
    if ownerCall("reconcile") == nil {
        try? Store.writeData(Data(Policy.controlKeys(store.all(), gate: selfPath(), home: home.root.path).utf8), p.authorizedKeys)
        out("  the control service is not running: the Mac's key list is updated; the guest is brought in line when the service starts")
    }
}

func cmdAccess(_ a: Args) throws -> Int32 {
    let p = AccessPaths(home), store = GrantStore(p), m = manager()
    guard let sub = a.positional.first, sub != "help" else { out(accessUsage); return 0 }
    switch sub {
    case "init":
        guard let port = Int(try a.require("port")), (1024...65535).contains(port) else { throw CLIError("--port is a number from 1024 to 65535") }
        let ep = try a.require("endpoint").split(separator: ":").map(String.init)
        guard !ep.isEmpty, ep.count <= 2, ep[0].range(of: "^[A-Za-z0-9.-]+$", options: .regularExpression) != nil else { throw CLIError("--endpoint is <address> or <address>:<port>") }
        let listen = a.option("listen") ?? "0.0.0.0"
        guard listen.range(of: "^[0-9.]+$", options: .regularExpression) != nil else { throw CLIError("--listen is an IPv4 address of this Mac, or 0.0.0.0") }
        try home.ensure(p.dir)
        if !FileManager.default.fileExists(atPath: p.hostKey.path) {
            guard Shell.run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "utm-cli-control", "-f", p.hostKey.path]).ok else { throw CLIError("cannot make the host key") }
        }
        let c = ControlConfig(port: port, listen: listen, endpointHost: ep[0], endpointPort: ep.count == 2 ? (Int(ep[1]) ?? port) : port, user: NSUserName())
        try Store.write(c, p.config)
        row("control endpoint", "\(c.endpointHost):\(c.endpointPort) (this Mac listens on \(c.listen):\(c.port))"); row("host key", try controlKeyLine(p).fingerprint)
        out("Next: utm-cli access serve   (or: utm-cli access service install). If clients come from the internet, forward the\nport on your router to this Mac yourself. Nothing else on this Mac was changed.")
        return 0
    case "serve": try ControlService().run()
    case "fingerprint": row("control endpoint", try controlKeyLine(p).fingerprint); return 0
    case "service":
        let plist = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/org.utm-cli.access.plist"), domain = "gui/\(getuid())"
        switch try a.arg(1, "install, uninstall or status") {
        case "install":
            guard store.config() != nil else { throw CLIError("run utm-cli access init first") }
            let d: [String: Any] = ["Label": "org.utm-cli.access", "ProgramArguments": [selfPath(), "access", "serve"], "RunAtLoad": true, "KeepAlive": true, "ProcessType": "Interactive",
                                    "EnvironmentVariables": ["UTM_CLI_HOME": home.root.path], "StandardOutPath": "/dev/null", "StandardErrorPath": "/dev/null"]
            try PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0).write(to: plist)
            _ = Shell.run("/bin/launchctl", ["bootout", "\(domain)/org.utm-cli.access"])
            let r = Shell.run("/bin/launchctl", ["bootstrap", domain, plist.path]); guard r.ok else { throw CLIError("launchctl: \(r.stderr)") }
            out("installed: \(plist.path)\nIt runs while you are logged in at this Mac. macOS may ask once whether utm-cli may control UTM: allow it."); return 0
        case "uninstall":
            _ = Shell.run("/bin/launchctl", ["bootout", "\(domain)/org.utm-cli.access"]); try? FileManager.default.removeItem(at: plist); out("removed"); return 0
        default:
            let r = Shell.run("/bin/launchctl", ["print", "\(domain)/org.utm-cli.access"]); row("launch agent", r.ok ? "loaded" : "not installed")
            row("control service", ownerCall("ping", quiet: true) == 0 ? "running" : "not running"); return 0
        }
    case "grant":
        let i = try m.get(try a.arg(1, "instance name"))
        guard let key = PublicKey(line: (try? String(contentsOf: expand(try a.require("key")), encoding: .utf8)) ?? "") else { throw CLIError("--key must be a file with exactly one plain SSH public key") }
        let label = try a.require("label"); guard label.range(of: "^[A-Za-z0-9 ._-]{1,40}$", options: .regularExpression) != nil else { throw CLIError("--label is 1 to 40 letters, digits, spaces, dots, underscores or hyphens") }
        guard let exp = Clock.expiry(try a.require("expires")), exp > Date(), exp < Date().addingTimeInterval(366 * 86400) else { throw CLIError("--expires is a time from now up to a year: 30m, 2h, 7d or an ISO 8601 time") }
        func list(_ k: String, _ allowed: [String], _ def: [String]) throws -> [String] {
            guard let v = a.option(k) else { return def }
            let x = v == "none" ? [] : v.split(separator: ",").map(String.init)
            guard x.allSatisfy(allowed.contains) else { throw CLIError("--\(k) is a comma-separated list of: \(allowed.joined(separator: ", ")) (or none)") }
            return allowed.filter(x.contains)
        }
        let control = try list("control", Grant.controlActions, Grant.controlActions), guest = try list("guest", Grant.guestRights, ["shell"])
        guard selfPath().range(of: "^[A-Za-z0-9/._-]+$", options: .regularExpression) != nil, home.root.path.range(of: "^[A-Za-z0-9/._-]+$", options: .regularExpression) != nil else { throw CLIError("utm-cli is installed at a path with spaces or special characters; move it (for example to /usr/local/bin) before granting access") }
        var all = store.all()
        let fp = key.fingerprint
        guard !all.contains(where: { $0.active() && $0.keyData == key.data }) else { throw CLIError("refused: this key already has an active grant. One key, one grant: revoke the old one first") }
        guard let port = InstanceManager.freePort(from: 42600, avoiding: Set(all.map(\.relayPort))) else { throw CLIError("no free loopback port") }
        let g = Grant(id: Names.shortID(), label: label, instance: i.name, instanceID: i.id, keyType: key.type, keyData: key.data, fingerprint: fp, control: control, guest: guest,
                      created: Clock.iso(), expires: Clock.iso(exp), revoked: nil, relayPort: port)
        all.append(g); try store.save(all)
        row("grant", g.id); row("for", "\(g.label), key \(g.fingerprint)"); row("VM", "\(i.name) (\(i.id))"); row("control", control.joined(separator: ", ")); row("guest", guest.joined(separator: ", ")); row("expires", g.expires)
        afterGrantChange(p, store)
        out("Next: utm-cli access profile \(g.id) --output <folder>   and give that folder to the client."); return 0
    case "list":
        for g in store.all() { out("\(g.id)\t\(g.state())\t\(g.instance)\t\(g.label)\tcontrol:\(g.control.joined(separator: ","))\tguest:\(g.guest.joined(separator: ","))\texpires \(g.expires)") }
        return 0
    case "show":
        guard let g = store.find(try a.arg(1, "grant")) else { throw CLIError("no such grant") }
        row("grant", g.id); row("state", g.state()); row("label", g.label); row("key", "\(g.keyType) \(g.fingerprint)"); row("VM", "\(g.instance) (\(g.instanceID))")
        row("control", g.control.joined(separator: ", ")); row("guest", g.guest.joined(separator: ", ")); row("created", g.created); row("expires", g.expires)
        if let r = g.revoked { row("revoked", r) }
        return 0
    case "sessions":
        if ownerCall("sessions") == nil { out("the control service is not running: there are no open streams") }
        return 0
    case "disconnect":
        guard store.find(try a.arg(1, "grant")) != nil else { throw CLIError("no such grant") }
        guard let c = ownerCall("disconnect", ["grant": a.positional[1]]) else { out("the control service is not running: there are no open streams"); return 0 }
        return c
    case "revoke":
        var all = store.all()
        guard let x = all.firstIndex(where: { $0.id == (a.positional.count > 1 ? a.positional[1] : "") }) else { throw CLIError("no such grant") }
        if all[x].revoked == nil { all[x].revoked = Clock.iso(); try store.save(all) }
        out("revoked: \(all[x].id) (\(all[x].label))")
        afterGrantChange(p, store); return 0
    case "profile":
        guard let g = store.find(try a.arg(1, "grant")) else { throw CLIError("no such grant") }
        guard g.active() else { throw CLIError("grant \(g.id) is \(g.state())") }
        guard let cfg = store.config() else { throw CLIError("run utm-cli access init first") }
        let i = try m.get(g.instance), prof = try m.profile(i), ck = try controlKeyLine(p)
        var guestKey = "", guestFP = ""
        if !g.guest.isEmpty {
            let pp = m.paths(i.name)
            let c = SSHClient(user: prof.user, endpoint: Endpoint(host: "127.0.0.1", port: 0), key: pp.key, knownHosts: pp.knownHosts, alias: m.alias(i))
            guard let k = c.hostKeyLine() else { throw CLIError("the guest's host key is not known yet. Start the instance once (utm-cli instance start \(i.name)), then make the profile") }
            guestKey = k; guestFP = c.hostKeyFingerprint()
        }
        let files = Render.profile(.init(grant: g, config: cfg, controlHostKey: ck.line, guestHostKey: guestKey, guestUser: prof.user, guestAlias: "utm-guest-\(g.instance)", controlAlias: "utm-control-\(g.instance)",
                                         desktopPort: prof.desktopPort, apiPort: prof.apiPort, desktopKind: prof.desktopKind, controlFingerprint: ck.fingerprint, guestFingerprint: guestFP))
        let dir = expand(try a.require("output"))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (n, t) in files { try t.write(to: dir.appendingPathComponent(n), atomically: true, encoding: .utf8) }
        row("profile", dir.path); row("files", files.keys.sorted().joined(separator: ", "))
        row("control endpoint", ck.fingerprint); if !guestFP.isEmpty { row("guest SSH", guestFP) }
        out("Give the folder to the client and confirm the fingerprints over a separate channel. It holds no secret."); return 0
    default: out(accessUsage); return 2
    }
}

func cmdDesktop(_ a: Args) throws -> Int32 {
    let m = manager(), sub = try a.arg(0, "enable, disable or status"), i = try m.get(try a.arg(1, "instance name")), p = try m.profile(i), c = try m.ssh(i)
    let cred = m.paths(i.name).desktopCredential
    switch sub {
    case "enable":
        // A fresh credential for this instance: made here, kept in the instance's private folder (mode 600) and sent
        // to the guest on standard input. It is never a command-line argument and never printed unless asked.
        var bytes = [UInt8](repeating: 0, count: 20); guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw CLIError("no random source") }
        // No look-alike characters (no 0/o, 1/l/i, 2/z, 5/s, u/v, g/q/9): the viewer types this by hand. 22 symbols, 20 of them: 89 bits.
        let alphabet = Array("abcdefhjkmnprtwxy34678"), chars = bytes.map { alphabet[Int($0) % alphabet.count] }
        let secret = stride(from: 0, to: 20, by: 5).map { String(chars[$0..<$0 + 5]) }.joined(separator: "-")
        let r1 = c.run("\(p.desktop) enable", timeout: 120); guard r1.ok else { throw CLIError("the guest could not enable its desktop: \(r1.out) \(r1.stderr)") }
        // A credential that is already in place is kept, so that repeating "enable" (for example after the one-time
        // permission step) changes nothing for a viewer. --new-credential replaces it.
        let keep = FileManager.default.fileExists(atPath: cred.path) && !a.flag("new-credential") && (r1.out.contains("credential=set") || r1.out.contains("password=P"))
        var r2 = r1
        if !keep {
            r2 = c.run("\(p.desktop) credential", input: secret + "\n", timeout: 120); guard r2.ok else { throw CLIError("the guest refused the credential: \(r2.out) \(r2.stderr)") }
            try Store.writeData(Data((secret + "\n").utf8), cred)
        }
        var j = i; j.desktop = true; try Store.write(j, m.paths(i.name).record)
        row("desktop", r2.out); row("user", p.user); row("credential", (keep ? "kept: " : "new: ") + "in \(cred.path) (mode 600). Show it with: utm-cli desktop status \(i.name) --print")
        if r2.out.contains("restart_required=yes") { out("Restart the instance so that automatic login uses the new password: utm-cli instance restart \(i.name)") }
        if r2.out.contains("permission=missing") {
            out("""
            The guest has not been given the Screen Sharing permission yet. macOS grants it only to a person at the guest's
            own screen. Once, for this instance, at this Mac:
              1. Open the VM's window in UTM (the instance is running).
              2. In the guest: System Settings, General, Sharing. Switch "Screen Sharing" on.
              3. Run: utm-cli desktop enable \(i.name)   again. It must then report permission=granted.
            """)
            return 3
        }
        return 0
    case "disable":
        let r = c.run("\(p.desktop) disable", timeout: 120); guard r.ok else { throw CLIError("the guest could not disable its desktop: \(r.out) \(r.stderr)") }
        try? FileManager.default.removeItem(at: cred)
        var j = i; j.desktop = false; try Store.write(j, m.paths(i.name).record)
        row("desktop", r.out); return 0
    case "status":
        row("desktop", c.run("\(p.desktop) status", timeout: 60).out); row("user", p.user)
        if a.flag("print") { row("credential", ((try? String(contentsOf: cred, encoding: .utf8)) ?? "none set").trimmingCharacters(in: .whitespacesAndNewlines)) }
        return 0
    default: throw CLIError("utm-cli desktop enable [--new-credential]|disable|status [--print] <instance>", code: 2)
    }
}

/// Optional shortcuts for the client. Each one is a plain ssh command with the profile; nothing else runs.
func cmdRemote(_ a: Args) throws -> Int32 {
    let dir = expand(try a.arg(0, "profile folder")), sub = try a.arg(1, "status, start, stop, restart, ssh, desktop or api")
    guard let conf = try? String(contentsOf: dir.appendingPathComponent("ssh_config"), encoding: .utf8),
          let host = conf.split(separator: "\n").first(where: { $0.hasPrefix("Host ") && $0.hasSuffix("-control") })?.dropFirst(5).dropLast(8) else { throw CLIError("no ssh_config profile in \(dir.path)") }
    let vm = String(host)
    func forward(_ needle: String) -> String? {
        ((try? String(contentsOf: dir.appendingPathComponent("README.txt"), encoding: .utf8)) ?? "").split(separator: "\n").first { $0.contains("-L ") && $0.contains(needle) }
            .flatMap { $0.split(separator: " ").drop { $0 != "-L" }.dropFirst().first.map(String.init) }
    }
    var argv = ["/usr/bin/ssh", "-F", "ssh_config"]
    switch sub {
    case "status", "start", "stop", "restart": argv += ["\(vm)-control", sub]
    case "ssh": argv += [vm] + a.positional.dropFirst(2)
    case "api": guard let f = forward("API") else { throw CLIError("this profile has no API tunnel") }; argv += ["-N", "-L", f, vm]; out("API tunnel open on http://\(f.split(separator: ":").prefix(2).joined(separator: ":")) until you press Ctrl-C")
    case "desktop": guard let f = forward("desktop tunnel") else { throw CLIError("this profile has no desktop tunnel") }; argv += ["-N", "-L", f, vm]; out("desktop tunnel open on \(f.split(separator: ":").prefix(2).joined(separator: ":")) until you press Ctrl-C")
    default: throw CLIError("utm-cli remote <profile-folder> status|start|stop|restart|ssh|desktop|api", code: 2)
    }
    guard chdir(dir.path) == 0 else { throw CLIError("cannot enter \(dir.path)") }
    execv("/usr/bin/ssh", argv.map { strdup($0) } + [nil]); throw CLIError("cannot run ssh")
}
