import Foundation
import UTMCore
import StockUTM

let accessUsage = """
utm-cli access: remote control of one instance for one person each. Run on the Mac that has the instances.

  utm-cli access init --endpoint <address[:port]> [--port 7777] [--listen 0.0.0.0]
        one-time setup: a host key and the settings of a separate SSH server on that port. Nothing is started,
        and Remote Login, the firewall and the router are not touched
  utm-cli access serve                 run the control service in this terminal until Ctrl-C
  utm-cli access enable | disable | remove     the same service as a LaunchAgent of your login session:
                                       start it now and at every login; stop it and keep it off; take it out
  utm-cli access status | diagnose     the service, its endpoint and the grants; a check of every part
  utm-cli access grant <instance> --key <key.pub> [--label <who>] [--expires <30m|2h|7d|ISO time>]
        assign the instance to that public key: one key per instance, one instance per key; without --expires
        until it is revoked
  utm-cli access revoke <instance | fingerprint>     end it now: connections closed, new ones refused
  utm-cli access list [--all]          instances, assigned users, open connections and when each was opened
  utm-cli access profile <instance> --output <folder> [--endpoint <address[:port]>]
        the SSH settings to hand to the user; --endpoint names another route to this Mac than the configured one
"""

let agentLabel = "utm-cli.access"

struct Access {
    let session = Session()
    var store: AccessStore { AccessStore(session.data) }
    var plist: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist") }
    var domain: String { "gui/\(getuid())" }

    /// Asks the running control service; nil when none answers.
    func service(_ op: String, line: (String) -> Void = { print("  \($0)") }) -> Int32? { ControlSocket.call(path: store.socket.path, ["op": op], line: line) }
    func launchctl(_ arguments: String...) -> ProcessResult { session.runner.run("/bin/launchctl", arguments, timeout: 30) }
    var agentLoaded: Bool { launchctl("print", "\(domain)/\(agentLabel)").ok }

    func requireConfig() throws -> AccessConfig {
        guard let c = store.config() else { throw UTMError(.missingData, "remote access is not set up. Run: utm-cli access init --endpoint <address[:port]>") }
        return c
    }
    func endpointKey() throws -> (line: String, fingerprint: String) {
        let file = store.hostKey.appendingPathExtension("pub")
        guard let f = Files.text(file)?.split(separator: " "), f.count >= 2 else { throw UTMError(.missingData, "the endpoint has no host key. Run: utm-cli access init") }
        let print = session.runner.run("/usr/bin/ssh-keygen", ["-lf", file.path]).out.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        return ("\(f[0]) \(f[1])", print)
    }
    /// Tells the service of a change and prints what it did about it.
    func applied() {
        if service("sync") == nil { say("the control service is not running: nothing is reachable from outside until it runs (utm-cli access enable)") }
    }
    func sessions() -> [String: [String]] {
        var out: [String: [String]] = [:]
        _ = service("sessions") { l in let f = l.components(separatedBy: "\t"); if f.count == 2 { out[f[0], default: []].append(f[1]) } }
        return out
    }

    func run(_ argv: [String]) throws {
        guard let verb = argv.first, verb != "help" else { print(accessUsage); return }
        let rest = Array(argv.dropFirst())
        switch verb {
        case "gate": try gateCommand(rest)
        case "serve": try AccessService().run()
        case "init":
            let a = try Arguments(rest, options: ["endpoint", "port", "listen"], flags: [])
            let port = try a.number("port") ?? 7777, listen = a.value("listen") ?? "0.0.0.0"
            guard (1024...65535).contains(port) else { throw UTMError("--port is a number from 1024 to 65535", code: 2) }
            let octets = listen.split(separator: ".", omittingEmptySubsequences: false)
            guard octets.count == 4, octets.allSatisfy({ (1...3).contains($0.count) && $0.allSatisfy { $0.isASCII && $0.isNumber } && UInt8($0) != nil }) else { throw UTMError("--listen is an IPv4 address of this Mac, or 0.0.0.0", code: 2) }
            let endpoint = try a.required("endpoint")
            guard let route = AccessConfig.route(endpoint, defaultPort: port) else { throw UTMError("--endpoint is <address> or <address>:<port>", code: 2) }
            try Files.makeDirectory(store.directory)
            if !Files.exists(store.hostKey) { try session.runner.require("making the endpoint's host key", "/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "utm-cli-access", "-f", store.hostKey.path]) }
            try Files.writeJSON(AccessConfig(port: port, listen: listen, endpoint: "\(route.host):\(route.port)", user: NSUserName()), to: store.configFile)
            print("endpoint   \(route.host):\(route.port)  (this Mac listens on \(listen):\(port))")
            print("host key   \(try endpointKey().fingerprint)")
            say("Next: utm-cli access enable. For users outside your network, forward the port on your router to this Mac yourself.")
        case "enable":
            _ = try requireConfig()
            let program = [try plainPath(executablePath(), "utm-cli"), "access", "serve"]
            let agent: [String: Any] = ["Label": agentLabel, "ProgramArguments": program, "RunAtLoad": true, "KeepAlive": true, "ProcessType": "Interactive", "LimitLoadToSessionType": "Aqua",
                                        "EnvironmentVariables": ["UTM_DATA": session.data.root.path], "StandardOutPath": "/dev/null", "StandardErrorPath": "/dev/null"]
            try Files.makeDirectory(plist.deletingLastPathComponent(), mode: 0o755)
            try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0).write(to: plist)
            _ = launchctl("bootout", "\(domain)/\(agentLabel)"); _ = launchctl("enable", "\(domain)/\(agentLabel)")
            // bootout returns before the old job has gone; loading the label again has to wait for that.
            for _ in 0..<50 where agentLoaded { Thread.sleep(forTimeInterval: 0.2) }
            let r = launchctl("bootstrap", domain, plist.path)
            guard r.ok else { throw UTMError("launchctl could not load \(plist.path): \(r.err)") }
            var up = false
            for _ in 0..<20 where !up { up = service("ping", line: { _ in }) == 0; if !up { Thread.sleep(forTimeInterval: 0.5) } }
            guard up else { throw UTMError("the LaunchAgent is loaded but the service does not answer; see \(store.log.path) and utm-cli access diagnose") }
            say("enabled: \(plist.path) runs utm-cli access serve now and at every login. The first request to UTM may ask once whether utm-cli may control UTM: allow it.")
        case "disable":
            _ = launchctl("bootout", "\(domain)/\(agentLabel)"); _ = launchctl("disable", "\(domain)/\(agentLabel)")
            Thread.sleep(forTimeInterval: 1)
            if service("ping", line: { _ in }) == 0 { say("the LaunchAgent is off and stays off at login, but a control service still answers: one started with utm-cli access serve in a terminal. Stop it there with Ctrl-C; until then remote access is open") }
            else { say("disabled: the service is stopped and stays off at login; the grants are kept. utm-cli access enable starts it again") }
        case "remove":
            _ = launchctl("bootout", "\(domain)/\(agentLabel)"); _ = launchctl("enable", "\(domain)/\(agentLabel)")
            try? FileManager.default.removeItem(at: plist)
            say("removed: the LaunchAgent is gone. The grants, the host key and the logs stay in \(store.directory.path); delete that folder to forget them")
        case "status":
            let c = try requireConfig()
            print("endpoint      \(c.endpoint)  (listens on \(c.listen):\(c.port), host key \(try endpointKey().fingerprint))")
            print("launch agent  \(Files.exists(plist) ? (agentLoaded ? "loaded" : "installed, not loaded") : "not installed")")
            var answer = "not running"
            _ = service("ping") { answer = $0 }
            print("service       \(answer)")
            print("grants        \(store.active().count) valid")
        case "diagnose": try diagnose()
        case "grant":
            let a = try Arguments(rest, options: ["key", "label", "expires"], flags: [])
            let name = try one(a, "access grant <instance> --key <key.pub> [--label <who>] [--expires <time>]")
            guard let record = try? session.copies.load(name), record.state == .ready else { throw UTMError(.missingData, "no instance named \(name)") }
            guard let text = Files.text(URL(fileURLWithPath: try a.required("key"))), let key = AccessKey(line: text), let fingerprint = key.fingerprint(runner: session.runner) else {
                throw UTMError(.invalidInput, "--key is a file with exactly one plain SSH public key")
            }
            let label = a.value("label") ?? "user"
            guard label.range(of: "^[A-Za-z0-9 ._-]{1,40}\\z", options: .regularExpression) != nil else { throw UTMError("--label is 1 to 40 letters, digits, spaces, dots, underscores or hyphens", code: 2) }
            var expires: Date?
            if let e = a.value("expires") {
                expires = Grant.expiry(e)
                guard expires != nil else { throw UTMError("--expires is a time ahead: 30m, 2h, 7d or an ISO 8601 time", code: 2) }
            }
            _ = try plainPath(executablePath(), "utm-cli"); _ = try plainPath(session.data.root.path, "the data folder")
            let g = try store.grant(key: key, fingerprint: fingerprint, label: label, instance: name, instanceID: record.id, expires: expires)
            print("granted   \(name) (\(record.id)) to \(g.fingerprint) (\(g.label)), until \(g.until)")
            applied()
            say("Next: utm-cli access profile \(name) --output <folder>, and give that folder to the user.")
        case "revoke":
            let which = try one(try Arguments(rest, options: [], flags: []), "access revoke <instance | fingerprint>")
            guard let g = try store.end(which, reason: "revoked") else { throw UTMError(.missingData, "no valid grant for \(which)") }
            print("revoked   \(g.instance) from \(g.fingerprint) (\(g.label))")
            applied()
        case "list":
            let a = try Arguments(rest, options: [], flags: ["all"])
            let grants = store.grants(), open = sessions()
            for r in session.copies.all() {
                let g = grants.first { $0.active() && $0.instance == r.name }
                print("\(r.name)\t\(r.kind.rawValue)\t\(session.copies.power(r.name))\t\(g.map { "\($0.fingerprint) (\($0.label)) until \($0.until)" } ?? "not assigned")")
                for t in g.flatMap({ open[$0.fingerprint] }) ?? [] { print("\t\tconnection open since \(t)") }
            }
            if a.flag("all") { for g in grants where !g.active() { print("ended\t\(g.instance)\t\(g.fingerprint) (\(g.label))\t\(g.state()) \(g.ended ?? g.until)") } }
        case "profile":
            let a = try Arguments(rest, options: ["output", "endpoint"], flags: [])
            let name = try one(a, "access profile <instance> --output <folder> [--endpoint <address[:port]>]"), c = try requireConfig()
            guard let g = store.active().first(where: { $0.instance == name }) else { throw UTMError(.missingData, "\(name) is not assigned to anyone") }
            guard let route = AccessConfig.route(a.value("endpoint") ?? c.endpoint, defaultPort: c.port) else { throw UTMError("--endpoint is <address> or <address>:<port>", code: 2) }
            let record = try session.copies.load(name)
            let guestKeys = (Files.text(session.copies.directory(name).appendingPathComponent("known_hosts")) ?? "").split(separator: "\n").map { $0.split(separator: " ") }
                .filter { $0.count >= 3 }.map { "\($0[1]) \($0[2])" }
            guard !guestKeys.isEmpty else { throw UTMError(.state, "the host key of \(name) is not known yet. Start it once (utm-cli start \(name)), then make the profile") }
            let key = try endpointKey()
            let files = AccessPolicy.profile(.init(grant: g, user: c.user, route: route, endpointKey: key.line, guestKeys: guestKeys, guestUser: record.kind.login, guest: record.kind,
                                                      interfaces: try record.plan?.interfaces() ?? [], guide: record.guide, autostart: record.plan?.startsAtBoot ?? true))
            let folder = URL(fileURLWithPath: try a.required("output"))
            try Files.makeDirectory(folder, mode: 0o755)
            for (file, text) in files { try Files.write(text, to: folder.appendingPathComponent(file), mode: 0o644) }
            print("profile    \(folder.path)  (\(files.keys.sorted().joined(separator: ", ")))")
            print("route      \(route.host):\(route.port)")
            print("endpoint   \(key.fingerprint)")
            for k in guestKeys { print("guest      \(AccessKey(line: k)?.fingerprint(runner: session.runner) ?? "?")") }
            say("Give the folder to the user and confirm the fingerprints over another channel. It holds no secret.")
        default: say(accessUsage); exit(2)
        }
    }

    /// Every part the remote path depends on, each on its own line. Exits 1 when one of them is not in order.
    func diagnose() throws {
        var failed = false
        func check(_ what: String, _ ok: Bool, _ detail: String) { print("\(ok ? "ok  " : "FAIL") \(what): \(detail)"); if !ok { failed = true } }
        let c = store.config()
        check("setup", c != nil, c.map { "endpoint \($0.endpoint), listening on \($0.listen):\($0.port)" } ?? "run utm-cli access init")
        check("host key", (try? endpointKey()) != nil, (try? endpointKey().fingerprint) ?? "missing")
        check("executable", (try? plainPath(executablePath(), "utm-cli")) != nil, executablePath())
        if Files.exists(store.sshdConfig) {
            let t = session.runner.run("/usr/sbin/sshd", ["-t", "-f", store.sshdConfig.path])
            check("SSH server settings", t.ok, t.ok ? store.sshdConfig.path : t.err)
        }
        check("launch agent", Files.exists(plist) && agentLoaded, Files.exists(plist) ? (agentLoaded ? "loaded in this login session" : "installed, not loaded") : "not installed (the service may still run in a terminal)")
        var answer = "no answer on \(store.socket.path)"
        let up = service("ping") { answer = $0 } == 0
        check("service", up, answer)
        if let c {
            let host = c.listen == "0.0.0.0" ? "127.0.0.1" : c.listen
            check("port", Network.portOpen(host, c.port, runner: session.runner), "\(host):\(c.port) \(up ? "" : "(expected closed while the service is stopped)")")
        }
        if up { var utm = ""; check("UTM", service("utm") { utm = $0 } == 0, utm) }
        print("     logs: \(store.log.path), \(store.sshdLog.path)")
        if failed { exit(1) }
    }
}
